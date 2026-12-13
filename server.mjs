import http from "node:http";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import zlib from "node:zlib";
import { execFileSync, spawn } from "node:child_process";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const SERVER_REAL_DIR = fs.realpathSync(__dirname);

// ============================================================
// 1. Configuration & Protected System Storage
// ============================================================
const DATA_DIR = process.env.MCP_DATA_DIR
  ? path.resolve(process.env.MCP_DATA_DIR)
  : path.join(SERVER_REAL_DIR, ".data");
const BACKUP_DIR = path.join(DATA_DIR, "backups");
const TRASH_DIR = path.join(DATA_DIR, "trash");
const CONFIG_PATH = path.join(SERVER_REAL_DIR, "config.json");
const SNAPSHOTS_INDEX_PATH = path.join(DATA_DIR, "snapshots-index.json");
const WORKSPACES_HISTORY_PATH = path.join(DATA_DIR, "workspaces-history.json");
const GLOBAL_MEMORY_PATH = path.join(DATA_DIR, "memory.md");
const MASTER_KEY_PATH = path.join(DATA_DIR, "master.key");
const OAUTH_STATE_PATH = path.join(DATA_DIR, "oauth-state.enc");
const POLICY_STATE_PATH = path.join(DATA_DIR, "policy-state.enc");
const SERVER_LOG_PATH = path.join(DATA_DIR, "server.log");
const OVERLAY_TOKEN_PATH = path.join(DATA_DIR, "overlay.token");

for (const dir of [DATA_DIR, BACKUP_DIR, TRASH_DIR]) {
  if (!fs.existsSync(dir)) {
    fs.mkdirSync(dir, { recursive: true });
  }
}

function appendRotatingLog(level, args) {
  try {
    if (fs.existsSync(SERVER_LOG_PATH)) {
      const st = fs.statSync(SERVER_LOG_PATH);
      if (st.size > 1024 * 1024) {
        const tail = fs.readFileSync(SERVER_LOG_PATH, "utf8").slice(-512 * 1024);
        fs.writeFileSync(SERVER_LOG_PATH, tail, "utf8");
      }
    }
    const line = `[${new Date().toISOString()}] [${level}] ${args
      .map((a) => (typeof a === "string" ? a : JSON.stringify(a)))
      .join(" ")}\n`;
    fs.appendFileSync(SERVER_LOG_PATH, line, "utf8");
  } catch {
    // ignore logging failure
  }
}

const origLog = console.log.bind(console);
const origWarn = console.warn.bind(console);
const origErr = console.error.bind(console);
console.log = (...args) => {
  appendRotatingLog("INFO", args);
  origLog(...args);
};
console.warn = (...args) => {
  appendRotatingLog("WARN", args);
  origWarn(...args);
};
console.error = (...args) => {
  appendRotatingLog("ERROR", args);
  origErr(...args);
};

function getOrCreateMasterKey() {
  if (fs.existsSync(MASTER_KEY_PATH)) {
    const buf = fs.readFileSync(MASTER_KEY_PATH);
    if (buf.length === 32) return buf;
  }
  const key = crypto.randomBytes(32);
  fs.writeFileSync(MASTER_KEY_PATH, key, { mode: 0o600 });
  return key;
}

const MASTER_KEY = getOrCreateMasterKey();

function saveEncryptedJson(filePath, data) {
  try {
    const iv = crypto.randomBytes(12);
    const cipher = crypto.createCipheriv("aes-256-gcm", MASTER_KEY, iv);
    const plaintext = Buffer.from(JSON.stringify(data), "utf8");
    const encrypted = Buffer.concat([cipher.update(plaintext), cipher.final()]);
    const tag = cipher.getAuthTag();
    const payload = Buffer.concat([iv, tag, encrypted]);
    const tmp = `${filePath}.tmp`;
    fs.writeFileSync(tmp, payload, { mode: 0o600 });
    fs.renameSync(tmp, filePath);
  } catch (err) {
    console.error(`[Storage] 加密保存状态失败: ${err.message}`);
  }
}

function loadEncryptedJson(filePath) {
  if (!fs.existsSync(filePath)) return null;
  try {
    const payload = fs.readFileSync(filePath);
    if (payload.length < 28) return null;
    const iv = payload.subarray(0, 12);
    const tag = payload.subarray(12, 28);
    const encrypted = payload.subarray(28);
    const decipher = crypto.createDecipheriv("aes-256-gcm", MASTER_KEY, iv);
    decipher.setAuthTag(tag);
    const decrypted = Buffer.concat([decipher.update(encrypted), decipher.final()]);
    return JSON.parse(decrypted.toString("utf8"));
  } catch (err) {
    console.error(`[Storage] 解密读取状态失败 (将重新初始化): ${err.message}`);
    return null;
  }
}

function detectTailscaleOrigin() {
  const candidates = [
    "C:\\Program Files\\Tailscale\\tailscale.exe",
    "tailscale",
  ];
  for (const bin of candidates) {
    try {
      const out = execFileSync(bin, ["status", "--json"], {
        encoding: "utf8",
        timeout: 3000,
        stdio: ["ignore", "pipe", "ignore"],
      });
      const parsed = JSON.parse(out);
      const dnsName = String(parsed?.Self?.DNSName || "").replace(/\.$/, "");
      if (dnsName) return `https://${dnsName}`;
    } catch {
      // ignore if tailscale CLI unavailable in current environment
    }
  }
  return "";
}

function generateSecurePin() {
  return String(crypto.randomInt(100000, 1000000));
}

function loadConfig() {
  const configPath = path.join(SERVER_REAL_DIR, "config.json");
  let fileCfg = {};
  if (fs.existsSync(configPath)) {
    try {
      fileCfg = JSON.parse(fs.readFileSync(configPath, "utf8"));
    } catch (err) {
      console.error(`[Config] 读取 config.json 失败: ${err.message}`);
    }
  }

  const rawWs =
    process.env.MCP_WORKSPACE ||
    fileCfg.workspaceDir ||
    path.join(SERVER_REAL_DIR, "..", "workspace");
  const workspaceDir = process.env.MCP_WORKSPACE
    ? path.resolve(process.env.MCP_WORKSPACE)
    : path.isAbsolute(rawWs)
      ? path.resolve(rawWs)
      : path.resolve(SERVER_REAL_DIR, rawWs);
  const port = Number(process.env.MCP_PORT || fileCfg.port || 8787);
  const adminPort = Number(process.env.MCP_ADMIN_PORT || fileCfg.adminPort || 8788);
  const host = "127.0.0.1"; // 强制仅绑定本机回环地址，杜绝局域网直接暴露
  const maxFileBytes = Number(fileCfg.maxFileBytes || 2 * 1024 * 1024);
  const defaultPermissionMode = ["read_only", "auto_workspace", "full_access"].includes(
    fileCfg.defaultPermissionMode
  )
    ? fileCfg.defaultPermissionMode
    : "auto_workspace";

  const rawOrigin = (
    process.env.MCP_PUBLIC_ORIGIN ||
    fileCfg.publicOrigin ||
    detectTailscaleOrigin() ||
    `http://127.0.0.1:${port}`
  )
    .trim()
    .replace(/\/+$/, "");

  const allowedRedirectHosts = new Set([
    "oauth-redirect.googleusercontent.com",
    "oauth-redirect-sandbox.googleusercontent.com",
    "oauth-redirect-test.googleusercontent.com",
    "vertexaisearch.cloud.google.com",
    ...(Array.isArray(fileCfg.allowedRedirectHosts) ? fileCfg.allowedRedirectHosts : []),
  ]);

  const initialPin =
    process.env.MCP_PIN && /^\d{6}$/.test(process.env.MCP_PIN)
      ? process.env.MCP_PIN
      : generateSecurePin();

  return {
    workspaceDir,
    port,
    adminPort,
    host,
    maxFileBytes,
    defaultPermissionMode,
    publicOrigin: rawOrigin,
    allowedRedirectHosts,
    initialPin,
  };
}

const CONFIG = loadConfig();

if (!fs.existsSync(CONFIG.workspaceDir)) {
  fs.mkdirSync(CONFIG.workspaceDir, { recursive: true });
}
let WORKSPACE_REAL = fs.realpathSync(CONFIG.workspaceDir);
if (
  WORKSPACE_REAL.toLowerCase() === SERVER_REAL_DIR.toLowerCase() ||
  path.resolve(WORKSPACE_REAL).toLowerCase().startsWith(path.resolve(DATA_DIR).toLowerCase())
) {
  throw new Error(
    "安全配置错误：禁止将 MCP 服务器源码根目录本身或 .data 设为工作区，请使用独立目录（如 ../workspace 或 ./workspace）"
  );
}

// 文件修改快照索引（支持一键撤销回滚，最多保留最近 50 条）
const MAX_SNAPSHOTS = 50;
function loadSnapshotsIndex() {
  try {
    if (fs.existsSync(SNAPSHOTS_INDEX_PATH)) {
      const parsed = JSON.parse(fs.readFileSync(SNAPSHOTS_INDEX_PATH, "utf8"));
      if (Array.isArray(parsed)) return parsed.slice(0, MAX_SNAPSHOTS);
    }
  } catch {}
  return [];
}
let recentSnapshots = loadSnapshotsIndex();

function saveSnapshotsIndex() {
  try {
    fs.writeFileSync(SNAPSHOTS_INDEX_PATH, JSON.stringify(recentSnapshots.slice(0, MAX_SNAPSHOTS), null, 2), "utf8");
  } catch (err) {
    console.error(`[Snapshot] 保存快照索引失败: ${err.message}`);
  }
}

function recordFileSnapshot({
  tool,
  targetPath,
  sourcePath = null,
  backupPath = null,
  trashPath = null,
  existedBefore = true,
}) {
  const entry = {
    id: crypto.randomBytes(4).toString("hex"),
    time: new Date().toISOString(),
    tool,
    targetPath,
    ...(sourcePath ? { sourcePath, sourceDisplayPath: formatDisplayPath(sourcePath) } : {}),
    displayPath: formatDisplayPath(targetPath),
    existedBefore,
    backupPath,
    trashPath,
    reverted: false,
  };
  recentSnapshots.unshift(entry);
  if (recentSnapshots.length > MAX_SNAPSHOTS) {
    recentSnapshots.length = MAX_SNAPSHOTS;
  }
  saveSnapshotsIndex();
  notifyOverlay("sync");
  return entry;
}

function renameCaseOnlySafeSync(srcPath, destPath) {
  try {
    fs.renameSync(srcPath, destPath);
  } catch {
    const tmpPath = `${srcPath}.__case_tmp_${crypto.randomBytes(4).toString("hex")}`;
    fs.renameSync(srcPath, tmpPath);
    fs.renameSync(tmpPath, destPath);
  }
}

function moveFileSafeCrossVolume(fromPath, toPath) {
  if (fromPath.toLowerCase() === toPath.toLowerCase()) {
    if (fromPath !== toPath) {
      renameCaseOnlySafeSync(fromPath, toPath);
    }
    return;
  }
  fs.mkdirSync(path.dirname(toPath), { recursive: true });
  try {
    fs.renameSync(fromPath, toPath);
  } catch {
    fs.copyFileSync(fromPath, toPath);
    fs.unlinkSync(fromPath);
  }
}

function undoSnapshotEntry(snapshotId = "") {
  const entry = snapshotId
    ? recentSnapshots.find((s) => s.id === snapshotId && !s.reverted)
    : recentSnapshots.find((s) => !s.reverted);
  if (!entry) {
    throw new Error(snapshotId ? `未找到可回滚的快照: ${snapshotId}` : "当前没有可回滚的文件修改记录");
  }
  assertNotHardBlocked(entry.targetPath, entry.targetPath, entry.targetPath, true);
  if (entry.sourcePath) {
    assertNotHardBlocked(entry.sourcePath, entry.sourcePath, entry.sourcePath, true);
  }

  if (entry.tool === "delete_file") {
    if (!entry.trashPath || !fs.existsSync(entry.trashPath)) {
      throw new Error(`回收站备份文件已丢失，无法恢复: ${entry.displayPath}`);
    }
    fs.mkdirSync(path.dirname(entry.targetPath), { recursive: true });
    fs.copyFileSync(entry.trashPath, entry.targetPath);
  } else if (entry.tool === "move_file" && entry.sourcePath) {
    if (!fs.existsSync(entry.targetPath)) {
      throw new Error(`移动后的目标文件已不存在，无法自动移回原位: ${entry.displayPath}`);
    }
    moveFileSafeCrossVolume(entry.targetPath, entry.sourcePath);
    if (entry.existedBefore && entry.backupPath && fs.existsSync(entry.backupPath)) {
      fs.mkdirSync(path.dirname(entry.targetPath), { recursive: true });
      fs.copyFileSync(entry.backupPath, entry.targetPath);
    }
  } else if (entry.existedBefore) {
    if (!entry.backupPath || !fs.existsSync(entry.backupPath)) {
      throw new Error(`修改前备份文件已丢失，无法回滚: ${entry.displayPath}`);
    }
    fs.mkdirSync(path.dirname(entry.targetPath), { recursive: true });
    fs.copyFileSync(entry.backupPath, entry.targetPath);
  } else {
    // 原本是新建（或复制生成）的文件：撤销时移入隔离回收站，避免彻底丢失
    if (fs.existsSync(entry.targetPath) && fs.lstatSync(entry.targetPath).isFile()) {
      const stamp = new Date().toISOString().replace(/[:.]/g, "-");
      const trashPath = path.join(TRASH_DIR, `${safeBackupPathSegment(entry.targetPath)}.undo-${stamp}`);
      moveFileSafeCrossVolume(entry.targetPath, trashPath);
    }
  }

  entry.reverted = true;
  entry.revertedAt = new Date().toISOString();
  saveSnapshotsIndex();
  pushAuditLog({
    type: "snapshot_reverted",
    id: entry.id,
    tool: entry.tool,
    path: formatDisplayPath(entry.targetPath),
  });
  console.log(`[快照回滚] 已撤销 #${entry.id} (${entry.tool} -> ${entry.targetPath})`);
  notifyOverlay("sync");
  return entry;
}

function decodeTextBufferSafe(buf) {
  if (!Buffer.isBuffer(buf)) {
    return { isBinary: false, encoding: "utf8", hasUtf8Bom: false, text: String(buf || "") };
  }
  if (buf.length >= 3 && buf[0] === 0xef && buf[1] === 0xbb && buf[2] === 0xbf) {
    const body = buf.subarray(3);
    if (body.includes(0)) return { isBinary: true, encoding: null, hasUtf8Bom: false, text: "" };
    return { isBinary: false, encoding: "utf8-bom", hasUtf8Bom: true, text: body.toString("utf8") };
  }
  if (buf.length >= 2 && buf[0] === 0xff && buf[1] === 0xfe) {
    // Windows PowerShell 5.1 Out-File / > 默认生成的 UTF-16LE BOM 文本
    const body = buf.subarray(2);
    return { isBinary: false, encoding: "utf16le", hasUtf8Bom: false, text: body.toString("utf16le") };
  }
  if (buf.length >= 2 && buf[0] === 0xfe && buf[1] === 0xff) {
    // UTF-16BE BOM 文本
    const body = buf.subarray(2);
    const swapped = Buffer.allocUnsafe(body.length - (body.length % 2));
    for (let i = 0; i + 1 < body.length; i += 2) {
      swapped[i] = body[i + 1];
      swapped[i + 1] = body[i];
    }
    return { isBinary: false, encoding: "utf16be", hasUtf8Bom: false, text: swapped.toString("utf16le") };
  }
  if (buf.includes(0)) {
    return { isBinary: true, encoding: null, hasUtf8Bom: false, text: "" };
  }
  return { isBinary: false, encoding: "utf8", hasUtf8Bom: false, text: buf.toString("utf8") };
}

function readDiffTextSafe(filePath, maxBytes = 512 * 1024) {
  if (!filePath || !fs.existsSync(filePath)) {
    return { ok: false, missing: true, text: "", reason: "文件或备份不存在" };
  }
  const st = fs.lstatSync(filePath);
  if (!st.isFile()) {
    return { ok: false, missing: false, text: "", reason: "目标不是普通文件" };
  }
  if (st.size > maxBytes) {
    return {
      ok: false,
      missing: false,
      text: "",
      reason: `文件体积 (${(st.size / 1024).toFixed(1)}KB) 超过预览上限 (${Math.round(maxBytes / 1024)}KB)`,
    };
  }
  const buf = fs.readFileSync(filePath);
  const decoded = decodeTextBufferSafe(buf);
  if (decoded.isBinary) {
    return { ok: false, missing: false, text: "", reason: "二进制文件不支持文本差异预览" };
  }
  return { ok: true, missing: false, text: decoded.text };
}

function computeCompactDiff(beforeText, afterText, contextLines = 2, maxOutputLines = 160) {
  const oldLines = beforeText === "" ? [] : beforeText.split(/\r?\n/);
  const newLines = afterText === "" ? [] : afterText.split(/\r?\n/);

  let prefix = 0;
  while (prefix < oldLines.length && prefix < newLines.length && oldLines[prefix] === newLines[prefix]) {
    prefix += 1;
  }

  let suffix = 0;
  while (
    suffix < oldLines.length - prefix &&
    suffix < newLines.length - prefix &&
    oldLines[oldLines.length - 1 - suffix] === newLines[newLines.length - 1 - suffix]
  ) {
    suffix += 1;
  }

  const oldMid = oldLines.slice(prefix, oldLines.length - suffix);
  const newMid = newLines.slice(prefix, newLines.length - suffix);

  if (oldMid.length === 0 && newMid.length === 0) {
    return { addedLines: 0, removedLines: 0, truncated: false, lines: [] };
  }

  const rawOps = [];
  let addedLines = 0;
  let removedLines = 0;

  if (oldMid.length * newMid.length <= 160_000) {
    const m = oldMid.length;
    const n = newMid.length;
    const stride = n + 1;
    const dp = new Int32Array((m + 1) * stride);
    for (let i = m - 1; i >= 0; i--) {
      const row = i * stride;
      const nextRow = (i + 1) * stride;
      for (let j = n - 1; j >= 0; j--) {
        if (oldMid[i] === newMid[j]) {
          dp[row + j] = dp[nextRow + j + 1] + 1;
        } else {
          const a = dp[nextRow + j];
          const b = dp[row + j + 1];
          dp[row + j] = a >= b ? a : b;
        }
      }
    }
    let i = 0;
    let j = 0;
    while (i < m && j < n) {
      if (oldMid[i] === newMid[j]) {
        rawOps.push({ type: "ctx", oldNo: prefix + i + 1, newNo: prefix + j + 1, text: oldMid[i] });
        i += 1;
        j += 1;
      } else if (dp[(i + 1) * stride + j] >= dp[i * stride + (j + 1)]) {
        rawOps.push({ type: "del", oldNo: prefix + i + 1, newNo: null, text: oldMid[i] });
        removedLines += 1;
        i += 1;
      } else {
        rawOps.push({ type: "add", oldNo: null, newNo: prefix + j + 1, text: newMid[j] });
        addedLines += 1;
        j += 1;
      }
    }
    while (i < m) {
      rawOps.push({ type: "del", oldNo: prefix + i + 1, newNo: null, text: oldMid[i] });
      removedLines += 1;
      i += 1;
    }
    while (j < n) {
      rawOps.push({ type: "add", oldNo: null, newNo: prefix + j + 1, text: newMid[j] });
      addedLines += 1;
      j += 1;
    }
  } else {
    removedLines = oldMid.length;
    addedLines = newMid.length;
    const halfCap = Math.floor(maxOutputLines / 2);
    for (let i = 0; i < Math.min(oldMid.length, halfCap); i++) {
      rawOps.push({ type: "del", oldNo: prefix + i + 1, newNo: null, text: oldMid[i] });
    }
    for (let j = 0; j < Math.min(newMid.length, halfCap); j++) {
      rawOps.push({ type: "add", oldNo: null, newNo: prefix + j + 1, text: newMid[j] });
    }
  }

  // 把首尾上下文补齐一小段，并折叠中间未改变的行，只输出变更附近 hunk
  const preCtxStart = Math.max(0, prefix - contextLines);
  const fullOps = [];
  for (let k = preCtxStart; k < prefix; k++) {
    fullOps.push({ type: "ctx", oldNo: k + 1, newNo: k + 1, text: oldLines[k] });
  }
  fullOps.push(...rawOps);
  const sufStartOld = oldLines.length - suffix;
  const sufStartNew = newLines.length - suffix;
  for (let k = 0; k < Math.min(suffix, contextLines); k++) {
    fullOps.push({ type: "ctx", oldNo: sufStartOld + k + 1, newNo: sufStartNew + k + 1, text: oldLines[sufStartOld + k] });
  }

  const keep = new Uint8Array(fullOps.length);
  for (let idx = 0; idx < fullOps.length; idx++) {
    if (fullOps[idx].type !== "ctx") {
      const from = Math.max(0, idx - contextLines);
      const to = Math.min(fullOps.length - 1, idx + contextLines);
      for (let p = from; p <= to; p++) keep[p] = 1;
    }
  }

  const lines = [];
  let truncated = false;
  let inHunk = false;
  let prevLastOld = 0;
  let prevLastNew = 0;

  for (let idx = 0; idx < fullOps.length; idx++) {
    if (!keep[idx]) {
      inHunk = false;
      continue;
    }
    const op = fullOps[idx];
    if (!inHunk) {
      let endIdx = idx;
      while (endIdx + 1 < fullOps.length && keep[endIdx + 1]) endIdx += 1;
      let oStart = null;
      let nStart = null;
      let oCount = 0;
      let nCount = 0;
      for (let p = idx; p <= endIdx; p++) {
        const item = fullOps[p];
        if (item.oldNo !== null) {
          if (oStart === null) oStart = item.oldNo;
          oCount += 1;
        }
        if (item.newNo !== null) {
          if (nStart === null) nStart = item.newNo;
          nCount += 1;
        }
      }
      const hdrOld = oStart ?? prevLastOld + 1;
      const hdrNew = nStart ?? prevLastNew + 1;
      if (lines.length < maxOutputLines) {
        lines.push({
          type: "hunk",
          oldNo: null,
          newNo: null,
          text: `@@ -${hdrOld},${oCount} +${hdrNew},${nCount} @@`,
        });
      } else {
        truncated = true;
        break;
      }
      inHunk = true;
    }
    if (op.oldNo !== null) prevLastOld = op.oldNo;
    if (op.newNo !== null) prevLastNew = op.newNo;
    if (lines.length < maxOutputLines) {
      lines.push(op);
    } else {
      truncated = true;
      break;
    }
  }

  if (oldMid.length * newMid.length > 160_000) truncated = true;
  return { addedLines, removedLines, truncated, lines };
}

function getSnapshotDiffPreview(snapshotId = "") {
  const entry = snapshotId
    ? recentSnapshots.find((s) => s.id === snapshotId)
    : recentSnapshots.find((s) => !s.reverted) || recentSnapshots[0];

  if (!entry) {
    return { empty: true, message: "当前没有可预览的文件修改记录" };
  }

  let beforeText = "";
  let afterText = "";
  let note = "";

  if (entry.tool === "delete_file") {
    const trashRead = readDiffTextSafe(entry.trashPath);
    if (trashRead.ok) {
      beforeText = trashRead.text;
    } else {
      note = `无法读取回收站原文件：${trashRead.reason}`;
    }
    if (entry.reverted && fs.existsSync(entry.targetPath)) {
      const curRead = readDiffTextSafe(entry.targetPath);
      if (curRead.ok) afterText = curRead.text;
      note = "该删除操作已撤销恢复";
    }
  } else if (entry.tool === "move_file" && !entry.existedBefore) {
    // 纯移动/重命名（未覆盖旧文件）：文件内容本身未发生增删
    const probePath =
      entry.reverted && entry.sourcePath && fs.existsSync(entry.sourcePath)
        ? entry.sourcePath
        : entry.targetPath;
    if (probePath && fs.existsSync(probePath)) {
      const movedRead = readDiffTextSafe(probePath);
      if (movedRead.ok) {
        beforeText = movedRead.text;
        afterText = movedRead.text;
      } else {
        note = movedRead.reason;
      }
    }
    note = entry.reverted
      ? note
        ? `${note}；该移动/重命名已撤销移回原位`
        : "该移动/重命名已撤销移回原位"
      : note || "纯路径移动/重命名（文件内容未改动）";
  } else {
    if (entry.existedBefore) {
      const bakRead = readDiffTextSafe(entry.backupPath);
      if (bakRead.ok) {
        beforeText = bakRead.text;
      } else {
        note = `无法读取修改前备份：${bakRead.reason}`;
      }
    }

    // 若同一文件后续还有更新的未撤销快照，取紧邻下一次修改前的备份作为本次修改后的精确状态
    const entryIdx = recentSnapshots.indexOf(entry);
    let nextNewerBackup = "";
    for (let i = entryIdx - 1; i >= 0; i--) {
      const newer = recentSnapshots[i];
      if (!newer.reverted && newer.targetPath === entry.targetPath && newer.backupPath && fs.existsSync(newer.backupPath)) {
        nextNewerBackup = newer.backupPath;
      }
    }

    const fallbackAfter =
      entry.tool === "move_file" && entry.reverted && entry.sourcePath && fs.existsSync(entry.sourcePath)
        ? entry.sourcePath
        : entry.targetPath;
    const afterPath = nextNewerBackup || fallbackAfter;
    if (fs.existsSync(afterPath)) {
      const afterRead = readDiffTextSafe(afterPath);
      if (afterRead.ok) {
        afterText = afterRead.text;
      } else {
        note = note ? `${note}；${afterRead.reason}` : afterRead.reason;
      }
    } else if (!entry.reverted) {
      note = note ? `${note}；目标文件当前已不存在` : "目标文件当前已不存在";
    }
    if (entry.reverted && !note) {
      note = "该条修改已被撤销";
    }
  }

  const diff = computeCompactDiff(beforeText, afterText, 2, 160);
  let summaryText = "";
  if (entry.tool === "delete_file") {
    summaryText = `移入回收站 (-${diff.removedLines} 行)`;
  } else if (entry.tool === "move_file") {
    summaryText = `移动/重命名 (${entry.sourceDisplayPath || "原路径"} -> ${entry.displayPath})`;
  } else if (entry.tool === "copy_file") {
    summaryText = `复制文件 (${entry.sourceDisplayPath || "源路径"} -> ${entry.displayPath})`;
  } else if (!entry.existedBefore) {
    summaryText = `新建文件 (+${diff.addedLines} 行)`;
  } else {
    summaryText = `${entry.tool === "edit_file" ? "局部编辑" : "覆盖写入"} (+${diff.addedLines} / -${diff.removedLines} 行)`;
  }

  return {
    empty: false,
    id: entry.id,
    time: entry.time,
    tool: entry.tool,
    displayPath: entry.displayPath,
    targetPath: entry.targetPath,
    existedBefore: Boolean(entry.existedBefore),
    reverted: Boolean(entry.reverted),
    addedLines: diff.addedLines,
    removedLines: diff.removedLines,
    truncated: diff.truncated,
    summaryText,
    note,
    lines: diff.lines,
  };
}

const MAX_WORKSPACE_HISTORY = 6;
function loadWorkspaceHistory() {
  const list = [];
  try {
    if (fs.existsSync(WORKSPACES_HISTORY_PATH)) {
      const parsed = JSON.parse(fs.readFileSync(WORKSPACES_HISTORY_PATH, "utf8"));
      if (Array.isArray(parsed)) {
        for (const item of parsed) {
          const p = String(item || "").trim();
          if (p && fs.existsSync(p) && fs.statSync(p).isDirectory()) {
            const real = fs.realpathSync(p);
            if (!list.some((x) => x.toLowerCase() === real.toLowerCase())) {
              list.push(real);
            }
          }
        }
      }
    }
  } catch {}
  if (!list.some((x) => x.toLowerCase() === WORKSPACE_REAL.toLowerCase())) {
    list.unshift(WORKSPACE_REAL);
  }
  return list.slice(0, MAX_WORKSPACE_HISTORY);
}
let recentWorkspaces = loadWorkspaceHistory();

function saveWorkspaceHistory() {
  try {
    fs.writeFileSync(
      WORKSPACES_HISTORY_PATH,
      JSON.stringify(recentWorkspaces.slice(0, MAX_WORKSPACE_HISTORY), null, 2),
      "utf8"
    );
  } catch {}
}

function recordWorkspaceHistory(dirPath) {
  const real = String(dirPath || "").trim();
  if (!real) return;
  recentWorkspaces = [
    real,
    ...recentWorkspaces.filter((x) => x.toLowerCase() !== real.toLowerCase()),
  ].slice(0, MAX_WORKSPACE_HISTORY);
  saveWorkspaceHistory();
}

function removeWorkspaceHistory(dirPath) {
  const target = String(dirPath || "").trim().toLowerCase();
  if (!target || target === WORKSPACE_REAL.toLowerCase()) return;
  recentWorkspaces = recentWorkspaces.filter((x) => x.toLowerCase() !== target);
  saveWorkspaceHistory();
  notifyOverlay("sync");
}

function switchWorkspaceDir(rawDir) {
  const input = String(rawDir || "").trim();
  if (!input) throw new Error("工作区路径不能为空");
  const resolved = path.resolve(input);
  if (!fs.existsSync(resolved) || !fs.statSync(resolved).isDirectory()) {
    throw new Error(`目标路径不存在或不是文件夹: ${resolved}`);
  }
  const realDir = fs.realpathSync(resolved);
  if (
    realDir.toLowerCase() === SERVER_REAL_DIR.toLowerCase() ||
    path.resolve(realDir).toLowerCase().startsWith(path.resolve(DATA_DIR).toLowerCase())
  ) {
    throw new Error("安全拒绝：禁止将 MCP 服务器源码目录本身或 .data 设为工作区");
  }
  assertNotHardBlocked(realDir, realDir, realDir, false);

  WORKSPACE_REAL = realDir;
  CONFIG.workspaceDir = realDir;
  recordWorkspaceHistory(realDir);
  try {
    let fileCfg = {};
    if (fs.existsSync(CONFIG_PATH)) {
      fileCfg = JSON.parse(fs.readFileSync(CONFIG_PATH, "utf8"));
    }
    fileCfg.workspaceDir = realDir;
    fs.writeFileSync(CONFIG_PATH, JSON.stringify(fileCfg, null, 2) + "\n", "utf8");
  } catch (err) {
    console.warn(`[Config] 持久化新工作区路径到 config.json 失败: ${err.message}`);
  }

  pushAuditLog({ type: "workspace_switched", path: realDir });
  console.log(`[工作区切换] 已切换默认主工作区为: ${realDir}`);
  notifyOverlay("sync");
  return realDir;
}

// ============================================================
// 2. Cryptographic Helpers & Bounded Maps (DoS Protection)
// ============================================================
function safeEqual(a, b) {
  if (typeof a !== "string" || typeof b !== "string") return false;
  const bufA = Buffer.from(a, "utf8");
  const bufB = Buffer.from(b, "utf8");
  if (bufA.length !== bufB.length) {
    // 保持恒定长度哈希比较，防止长度时序侧信道
    const hA = crypto.createHash("sha256").update(bufA).digest();
    const hB = crypto.createHash("sha256").update(bufB).digest();
    crypto.timingSafeEqual(hA, hB);
    return false;
  }
  return crypto.timingSafeEqual(bufA, bufB);
}

function setBoundedMap(map, key, value, maxEntries = 200) {
  if (map.has(key)) map.delete(key);
  map.set(key, value);
  while (map.size > maxEntries) {
    const oldestKey = map.keys().next().value;
    map.delete(oldestKey);
  }
}

// Per-IP & Global Sliding Window Rate Limiter
const rateBuckets = new Map();
function checkRateLimit(bucketKey, limit, windowMs) {
  const now = Date.now();
  let entry = rateBuckets.get(bucketKey);
  if (!entry || entry.resetAt <= now) {
    entry = { count: 0, resetAt: now + windowMs };
    setBoundedMap(rateBuckets, bucketKey, entry, 1000);
  }
  entry.count += 1;
  return entry.count <= limit;
}

function getClientKey(req) {
  const cfIp = String(req.headers["cf-connecting-ip"] || "").trim();
  const xff = String(req.headers["x-forwarded-for"] || "").split(",")[0].trim();
  return cfIp || xff || req.socket.remoteAddress || "local";
}

// ============================================================
// 3. Three-Tier Permission Engine & Hard Sandbox Guard
// ============================================================
// 256-bit 仅注入给 UI iframe (ui://) 与本地 8788 管理台的防伪造密钥（LLM 永远不可见）
const UI_CAPABILITY_SECRET = crypto.randomBytes(32).toString("base64url");
const LOCAL_ADMIN_CSRF = crypto.randomBytes(24).toString("base64url");
const OVERLAY_SECRET = crypto.randomBytes(24).toString("hex");

// 原生悬浮窗实时唤醒状态 (Long-polling wake queue)
let overlaySeq = 1;
let lastOverlayEvent = "init";
let lastOverlayPollAt = 0;
const overlayPollWaiters = new Set();
// 挂起等待用户在输入框上方点击放行的工具调用队列: approvalId -> Set<{ resolve }>
const approvalWaiters = new Map();

// 实时连接与长任务心跳状态追踪 (用于反馈“正在连接/正在工作/已断连”)
const SERVER_STARTED_AT = Date.now();
const PROGRESS_REPORT_INTERVAL_MS = 4_000;
const SSE_UPGRADE_DELAY_MS = 900;
let lastHttpRequestAt = 0;
let lastMcpRequestAt = 0;
let lastHandshakeAt = 0;
let lastClientName = "";
let lastProtocolVersion = "";
let totalToolCalls = 0;
let lastToolInfo = null;
const activeTasks = new Map();
let progressTicker = null;

function buildToolTitleMap() {
  return {
    open_permission_panel: "打开权限面板",
    get_workspace_info: "查看工作区信息",
    list_directory: "列出目录",
    read_file: "读取文件",
    read_multiple_files: "批量读取文件",
    read_media_file: "读取图片/音频",
    get_file_info: "获取文件属性与哈希",
    write_file: "写入文件",
    create_directory: "新建文件夹",
    move_file: "移动/重命名/复制",
    edit_file: "局部编辑文件",
    delete_file: "安全删除文件",
    compare_files: "对比文件差异",
    search_files: "搜索文件",
    run_command: "执行本机命令",
    get_directory_tree: "获取目录树",
    list_snapshots: "查看快照",
    undo_file_change: "撤销修改",
    read_memory: "读取记忆",
    save_memory: "保存记忆",
  };
}
const TOOL_TITLE_MAP = buildToolTitleMap();

function formatTaskProgressMessage(task, elapsedSec) {
  const label = task.title || task.toolName;
  const targetPart = task.target ? ` · ${task.target}` : "";
  const bytesPart = task.outputBytes > 0 ? ` · 输出 ${(task.outputBytes / 1024).toFixed(1)}KB` : "";
  return `[工作中] ${label}（${task.stage}，已持续 ${elapsedSec}s${bytesPart}${targetPart}）`;
}

function ensureProgressTicker() {
  if (progressTicker || activeTasks.size === 0) return;
  progressTicker = setInterval(() => {
    if (activeTasks.size === 0) {
      clearInterval(progressTicker);
      progressTicker = null;
      return;
    }
    const now = Date.now();
    for (const task of activeTasks.values()) {
      task.reportCount += 1;
      task.lastReportAt = now;
      const elapsedSec = Math.max(1, Math.round((now - task.startedAt) / 1000));
      const msg = formatTaskProgressMessage(task, elapsedSec);
      console.log(`${msg} [心跳 #${task.reportCount}]`);
      if (typeof task.onProgress === "function") {
        try {
          task.onProgress({ task, elapsedSec, message: msg });
        } catch {}
      }
    }
    notifyOverlay("progress");
  }, PROGRESS_REPORT_INTERVAL_MS);
  if (typeof progressTicker.unref === "function") progressTicker.unref();
}

function beginActiveTask({ toolName, target = "", stage = "正在执行", onProgress = null }) {
  const id = `TSK-${crypto.randomBytes(3).toString("hex").toUpperCase()}`;
  const now = Date.now();
  const task = {
    id,
    toolName,
    title: TOOL_TITLE_MAP[toolName] || toolName,
    target: String(target || "").slice(0, 140),
    stage,
    startedAt: now,
    lastReportAt: now,
    reportCount: 0,
    outputBytes: 0,
    onProgress,
  };
  activeTasks.set(id, task);
  ensureProgressTicker();
  notifyOverlay("activity");
  return task;
}

function updateActiveTask(taskId, patch = {}) {
  const task = activeTasks.get(taskId);
  if (!task) return null;
  Object.assign(task, patch);
  notifyOverlay("activity");
  return task;
}

function endActiveTask(taskId, outcome = {}) {
  const task = activeTasks.get(taskId);
  if (!task) return;
  activeTasks.delete(taskId);
  if (activeTasks.size === 0 && progressTicker) {
    clearInterval(progressTicker);
    progressTicker = null;
  }
  const finishedAt = Date.now();
  lastToolInfo = {
    name: task.toolName,
    title: task.title,
    target: task.target,
    status: outcome.status || "ok",
    error: outcome.error ? String(outcome.error).slice(0, 160) : "",
    startedAt: task.startedAt,
    finishedAt,
    durationMs: Math.max(0, finishedAt - task.startedAt),
  };
  notifyOverlay("activity");
}

function getRuntimeTelemetrySnapshot() {
  const now = Date.now();
  return {
    serverStartedAt: SERVER_STARTED_AT,
    now,
    uptimeSec: Math.max(0, Math.floor((now - SERVER_STARTED_AT) / 1000)),
    lastHttpRequestAt,
    lastMcpRequestAt,
    lastHandshakeAt,
    lastClientName,
    lastProtocolVersion,
    totalToolCalls,
    activeTasks: Array.from(activeTasks.values()).map((t) => ({
      id: t.id,
      toolName: t.toolName,
      title: t.title,
      target: t.target,
      stage: t.stage,
      startedAt: t.startedAt,
      elapsedSec: Math.max(0, Math.floor((now - t.startedAt) / 1000)),
      reportCount: t.reportCount,
      lastReportAt: t.lastReportAt,
      outputBytes: t.outputBytes || 0,
    })),
    lastTool: lastToolInfo,
  };
}

function isOverlayDaemonOnline() {
  return overlayPollWaiters.size > 0 || Date.now() - lastOverlayPollAt < 20_000;
}

function notifyOverlay(eventType = "update", focusApprovalId = "") {
  overlaySeq += 1;
  lastOverlayEvent = eventType;
  const payload = JSON.stringify({
    ok: true,
    seq: overlaySeq,
    event: eventType,
    snapshot: getPanelSnapshot(focusApprovalId, false),
  });
  for (const waiter of overlayPollWaiters) {
    clearTimeout(waiter.timer);
    try {
      waiter.res.writeHead(200, {
        "Content-Type": "application/json; charset=utf-8",
        "Cache-Control": "no-store",
      });
      waiter.res.end(payload);
    } catch {}
  }
  overlayPollWaiters.clear();
}

function resolveApprovalWaiters(approvalId, decision) {
  const set = approvalWaiters.get(approvalId);
  if (!set) return;
  approvalWaiters.delete(approvalId);
  for (const fn of set) {
    try {
      fn(decision);
    } catch {}
  }
}

function waitForApprovalDecision(approvalId, timeoutMs = 55_000) {
  return new Promise((resolve) => {
    let set = approvalWaiters.get(approvalId);
    if (!set) {
      set = new Set();
      approvalWaiters.set(approvalId, set);
    }
    const onDecision = (decision) => {
      clearTimeout(timer);
      resolve(decision);
    };
    const timer = setTimeout(() => {
      set.delete(onDecision);
      if (set.size === 0) approvalWaiters.delete(approvalId);
      resolve("timeout");
    }, timeoutMs);
    set.add(onDecision);
  });
}

const PERMISSION_MODES = {
  read_only: {
    id: "read_only",
    label: "只读模式",
    desc: "工作区内仅允许读取与搜索；任何写入/修改/删除及跨出工作区的访问均需手动审批。",
  },
  auto_workspace: {
    id: "auto_workspace",
    label: "自主处理",
    desc: "工作区与信任目录内允许自动读写（写前自动备份、删入回收站）；工作区外路径需手动审批。",
  },
  full_access: {
    id: "full_access",
    label: "完全放行",
    desc: "工作区内外的常规文件读写均自动放行（底层仍硬锁死 MCP 自身源码、系统目录与高危私钥区）。",
  },
};

const savedPolicy = loadEncryptedJson(POLICY_STATE_PATH);
let currentPermissionMode =
  savedPolicy?.mode && PERMISSION_MODES[savedPolicy.mode]
    ? savedPolicy.mode
    : CONFIG.defaultPermissionMode;

// 会话内用户手动点击“信任此目录”授权的额外目录集合 (realPath -> { path, addedAt })
const trustedDirs = new Map();
// 单次或短期放行通行证 (key -> { realPath, allowWrite, expiresAt, remainingUses })
const oneTimeGrants = new Map();
// 待审批队列 (approvalId -> { id, toolName, isWrite, targetPath, realCheckPath, reason, summary, status, createdAt, expiresAt })
const pendingApprovals = new Map();
// 最近审计日志
const auditLogs = [];

function persistPolicyState() {
  saveEncryptedJson(POLICY_STATE_PATH, {
    mode: currentPermissionMode,
    updatedAt: Date.now(),
  });
}

function pushAuditLog(entry) {
  auditLogs.unshift({
    time: new Date().toISOString(),
    ...entry,
  });
  if (auditLogs.length > 80) auditLogs.length = 80;
}

function isInsideDir(targetPath, rootDir) {
  const normRoot = path.resolve(rootDir).toLowerCase();
  const normTarget = path.resolve(targetPath).toLowerCase();
  if (normTarget === normRoot) return true;
  const prefix = normRoot.endsWith(path.sep) ? normRoot : normRoot + path.sep;
  return normTarget.startsWith(prefix);
}

const WINDOWS_RESERVED_NAMES = new Set([
  "con",
  "prn",
  "aux",
  "nul",
  "com1",
  "com2",
  "com3",
  "com4",
  "com5",
  "com6",
  "com7",
  "com8",
  "com9",
  "lpt1",
  "lpt2",
  "lpt3",
  "lpt4",
  "lpt5",
  "lpt6",
  "lpt7",
  "lpt8",
  "lpt9",
]);

const USER_HOME = os.homedir();
const HARD_BLOCKED_BOTH_DIRS = [
  SERVER_REAL_DIR, // 绝对禁止读写 MCP 服务器自身目录，彻底杜绝自篡改 RCE 与密钥泄露
  path.join(USER_HOME, ".ssh"),
  path.join(USER_HOME, ".gnupg"),
  path.join(USER_HOME, ".aws"),
  path.join(USER_HOME, ".kube"),
  path.join(USER_HOME, ".gemini"),
  path.join(USER_HOME, "AppData", "Local", "Tailscale"),
];

const HARD_BLOCKED_WRITE_DIRS = [
  "C:\\Windows",
  "C:\\Program Files",
  "C:\\Program Files (x86)",
  "C:\\ProgramData",
  "C:\\System Volume Information",
  "C:\\$Recycle.Bin",
];

function assertNotHardBlocked(rawInput, candidateAbs, resolvedRealProbe, isWrite) {
  if (typeof rawInput !== "string" || rawInput.includes("\u0000")) {
    throw new Error("安全拦截：路径包含非法控制字符");
  }

  // 拦截 NTFS Alternate Data Streams (除盘符第 2 位冒号外禁止任何冒号)
  const strippedDrive = candidateAbs.replace(/^[a-zA-Z]:/, "");
  if (strippedDrive.includes(":")) {
    throw new Error("安全拦截：禁止访问 NTFS 交换数据流 (ADS)");
  }

  // 拦截 Windows 保留设备名 (CON, NUL, COM1 等)
  const segments = candidateAbs.split(/[\\/]+/).filter(Boolean);
  for (const seg of segments) {
    const base = seg.split(".")[0].toLowerCase();
    if (WINDOWS_RESERVED_NAMES.has(base)) {
      throw new Error(`安全拦截：禁止访问系统保留设备名 (${seg})`);
    }
  }

  // 对字面绝对路径和已解析的真实物理路径双重执行禁区检查
  for (const checkPath of [candidateAbs, resolvedRealProbe]) {
    if (!checkPath) continue;

    for (const blockedDir of HARD_BLOCKED_BOTH_DIRS) {
      if (isInsideDir(checkPath, blockedDir)) {
        const isAllowedSubWorkspace =
          blockedDir === SERVER_REAL_DIR &&
          WORKSPACE_REAL.toLowerCase() !== SERVER_REAL_DIR.toLowerCase() &&
          isInsideDir(WORKSPACE_REAL, SERVER_REAL_DIR) &&
          !isInsideDir(WORKSPACE_REAL, DATA_DIR) &&
          isInsideDir(checkPath, WORKSPACE_REAL) &&
          !isInsideDir(checkPath, DATA_DIR);
        if (!isAllowedSubWorkspace) {
          throw new Error(
            "安全红线拦截：该目录属于受保护的核心安全禁区（含 MCP 服务自身或系统密钥区），禁止任何访问"
          );
        }
      }
    }

    const lowerParts = checkPath.toLowerCase().split(/[\\/]+/);
    // 禁止写入任何仓库的 .git 目录（防 Git Hooks / Config RCE）
    if (isWrite && lowerParts.includes(".git")) {
      throw new Error("安全红线拦截：禁止修改 .git 元数据与钩子目录");
    }

    if (isWrite) {
      for (const sysDir of HARD_BLOCKED_WRITE_DIRS) {
        if (isInsideDir(checkPath, sysDir)) {
          throw new Error("安全红线拦截：禁止修改操作系统核心目录");
        }
      }
      // 禁止直接将磁盘根目录本身作为文件覆写
      if (/^[a-zA-Z]:\\?$/.test(checkPath)) {
        throw new Error("安全红线拦截：禁止直接修改磁盘根目录");
      }
    }
  }
}

function resolveRealTargetPath(candidateAbs, preserveLeafCase = false) {
  if (preserveLeafCase && fs.existsSync(candidateAbs)) {
    try {
      const lstat = fs.lstatSync(candidateAbs);
      if (!lstat.isSymbolicLink()) {
        const parent = path.dirname(candidateAbs);
        if (parent !== candidateAbs) {
          const realParent = fs.existsSync(parent) ? fs.realpathSync(parent) : parent;
          return {
            realProbe: fs.realpathSync(candidateAbs),
            effectiveTarget: path.join(realParent, path.basename(candidateAbs)),
          };
        }
      }
    } catch {}
  }
  let probe = candidateAbs;
  const tailSegments = [];
  while (!fs.existsSync(probe)) {
    const parent = path.dirname(probe);
    if (parent === probe) break;
    tailSegments.unshift(path.basename(probe));
    probe = parent;
  }
  const realProbe = fs.existsSync(probe) ? fs.realpathSync(probe) : probe;
  const effectiveTarget =
    tailSegments.length > 0 ? path.join(realProbe, ...tailSegments) : realProbe;
  return { realProbe, effectiveTarget };
}

function isInsideAuthorizedZone(effectiveTarget) {
  if (isInsideDir(effectiveTarget, WORKSPACE_REAL)) return true;
  for (const dir of trustedDirs.keys()) {
    if (isInsideDir(effectiveTarget, dir)) return true;
  }
  return false;
}

function consumeMatchingGrant(effectiveTarget, isWrite, peekOnly = false) {
  const now = Date.now();
  const normKey = path.resolve(effectiveTarget).toLowerCase();
  for (const [id, grant] of oneTimeGrants.entries()) {
    if (grant.expiresAt <= now || grant.remainingUses <= 0) {
      oneTimeGrants.delete(id);
      continue;
    }
    if (grant.normPath === normKey && (!isWrite || grant.allowWrite)) {
      if (!peekOnly) {
        grant.remainingUses -= 1;
        if (grant.remainingUses <= 0) {
          oneTimeGrants.delete(id);
        }
      }
      return true;
    }
  }
  return false;
}

class ApprovalRequiredError extends Error {
  constructor(approval) {
    super(`需要用户审批放行 (#${approval.id})`);
    this.name = "ApprovalRequiredError";
    this.approval = approval;
  }
}

function createOrReuseApproval({ toolName, isWrite, targetPath, reason, summary, kind = "path", normKey = "" }) {
  const now = Date.now();
  // 默认以路径做唯一键；命令类审批由调用方传入派生键，避免把命令文本当成路径解析
  const normTarget = normKey || path.resolve(targetPath).toLowerCase();
  for (const existing of pendingApprovals.values()) {
    if (
      existing.status === "pending" &&
      existing.expiresAt > now &&
      existing.normTarget === normTarget &&
      existing.isWrite === isWrite &&
      existing.toolName === toolName
    ) {
      return existing;
    }
  }

  const id = `APR-${crypto.randomBytes(4).toString("hex").toUpperCase()}`;
  const approval = {
    id,
    toolName,
    isWrite,
    kind,
    targetPath,
    parentDir: fs.existsSync(targetPath) && fs.statSync(targetPath).isDirectory()
      ? targetPath
      : path.dirname(targetPath),
    normTarget,
    reason,
    summary,
    status: "pending",
    createdAt: now,
    expiresAt: now + 10 * 60 * 1000,
  };
  setBoundedMap(pendingApprovals, id, approval, 100);
  pushAuditLog({
    type: "approval_requested",
    id,
    tool: toolName,
    path: targetPath,
    reason,
  });
  console.log(`[审批挂起] #${id} | 工具: ${toolName} | 路径: ${targetPath} | 原因: ${reason}`);
  return approval;
}

function authorizeFileAccess({
  userPath = ".",
  isWrite = false,
  toolName,
  summary = "",
  peekOnly = false,
  preserveLeafCase = false,
}) {
  if (typeof userPath !== "string" || userPath.trim() === "") {
    userPath = ".";
  }
  const candidate = path.isAbsolute(userPath)
    ? path.resolve(userPath)
    : path.resolve(WORKSPACE_REAL, userPath);

  const { realProbe, effectiveTarget } = resolveRealTargetPath(candidate, preserveLeafCase);

  // 第一关：绝对安全红线（任何模式、任何审批均不可逾越）
  assertNotHardBlocked(userPath, candidate, realProbe, isWrite);
  assertNotHardBlocked(userPath, candidate, effectiveTarget, isWrite);

  // 第二关：检查是否已有用户刚刚点过批准的单次通行证
  if (consumeMatchingGrant(effectiveTarget, isWrite, peekOnly)) {
    return effectiveTarget;
  }

  const inZone = isInsideAuthorizedZone(effectiveTarget);

  // 第三关：根据当前三档权限选项卡判定
  if (currentPermissionMode === "full_access") {
    return effectiveTarget;
  }

  if (currentPermissionMode === "auto_workspace") {
    if (inZone) {
      return effectiveTarget;
    }
    const approval = createOrReuseApproval({
      toolName,
      isWrite,
      targetPath: effectiveTarget,
      reason: `目标路径位于默认工作区 (${WORKSPACE_REAL}) 之外`,
      summary,
    });
    throw new ApprovalRequiredError(approval);
  }

  // currentPermissionMode === "read_only"
  if (!isWrite && inZone) {
    return effectiveTarget;
  }

  const reason = !inZone
    ? `当前为「只读模式」且路径位于工作区之外`
    : `当前为「只读模式」，禁止自动执行写入/修改/删除操作`;
  const approval = createOrReuseApproval({
    toolName,
    isWrite,
    targetPath: effectiveTarget,
    reason,
    summary,
  });
  throw new ApprovalRequiredError(approval);
}

// ============================================================
// 4. Safe File Helpers & Tool Implementations
// ============================================================
function formatDisplayPath(absPath) {
  if (isInsideDir(absPath, WORKSPACE_REAL)) {
    const rel = path.relative(WORKSPACE_REAL, absPath);
    return rel === "" ? "." : rel.replace(/\\/g, "/");
  }
  return absPath;
}

function safeBackupPathSegment(absPath) {
  if (isInsideDir(absPath, WORKSPACE_REAL)) {
    return path.join("workspace", path.relative(WORKSPACE_REAL, absPath));
  }
  return path.join("external", absPath.replace(/^([a-zA-Z]):/, "drive_$1"));
}

function backupFileIfExists(absPath) {
  if (!fs.existsSync(absPath)) return null;
  const lstat = fs.lstatSync(absPath);
  if (!lstat.isFile()) return null;
  const stamp = new Date().toISOString().replace(/[:.]/g, "-");
  const relSeg = safeBackupPathSegment(absPath);
  const backupPath = path.join(BACKUP_DIR, `${relSeg}.${stamp}.bak`);
  fs.mkdirSync(path.dirname(backupPath), { recursive: true });
  fs.copyFileSync(absPath, backupPath);
  return path.relative(BACKUP_DIR, backupPath).replace(/\\/g, "/");
}

function assertAllowedKeys(args, allowed) {
  if (!args || typeof args !== "object" || Array.isArray(args)) {
    throw new Error("工具参数必须为 JSON 对象");
  }
  for (const key of Object.keys(args)) {
    if (!allowed.includes(key)) {
      throw new Error(`不支持的参数字段: ${key}`);
    }
  }
}

const IGNORED_SCAN_DIRS = new Set([
  ".git",
  "node_modules",
  ".venv",
  "__pycache__",
  ".next",
  "dist",
]);

function formatHumanSize(bytes) {
  const n = Number(bytes || 0);
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(2)} KB`;
  if (n < 1024 * 1024 * 1024) return `${(n / (1024 * 1024)).toFixed(2)} MB`;
  return `${(n / (1024 * 1024 * 1024)).toFixed(2)} GB`;
}

function computeFileSha256Sync(absPath, maxBytes = 50 * 1024 * 1024) {
  const st = fs.lstatSync(absPath);
  if (!st.isFile() || st.size > maxBytes) return null;
  const hash = crypto.createHash("sha256");
  const fd = fs.openSync(absPath, "r");
  try {
    const chunk = Buffer.allocUnsafe(64 * 1024);
    let bytesRead = 0;
    while ((bytesRead = fs.readSync(fd, chunk, 0, chunk.length, null)) > 0) {
      hash.update(chunk.subarray(0, bytesRead));
    }
    return hash.digest("hex");
  } finally {
    fs.closeSync(fd);
  }
}

function decodeXmlEntities(str) {
  return String(str || "")
    .replace(/&#x([0-9a-fA-F]+);/g, (_, hex) => {
      const cp = parseInt(hex, 16);
      return Number.isFinite(cp) ? String.fromCodePoint(cp) : "";
    })
    .replace(/&#(\d+);/g, (_, dec) => {
      const cp = parseInt(dec, 10);
      return Number.isFinite(cp) ? String.fromCodePoint(cp) : "";
    })
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&amp;/g, "&");
}

// 零外部依赖安全读取 ZIP (OpenXML .docx / .xlsx / .pptx) 指定条目，内置防 Zip Bomb 硬限流
function extractZipEntriesSafe(zipBuf, filterFn) {
  const MAX_SINGLE_ENTRY = 4 * 1024 * 1024;
  const MAX_TOTAL_UNCOMP = 8 * 1024 * 1024;
  const MAX_MATCHED_ENTRIES = 60;

  if (zipBuf.length < 22 || zipBuf.readUInt32LE(0) !== 0x04034b50) {
    throw new Error("无效的 OpenXML / ZIP 文件格式");
  }

  let eocdOffset = -1;
  const minSearch = Math.max(0, zipBuf.length - 65558);
  for (let i = zipBuf.length - 22; i >= minSearch; i--) {
    if (zipBuf.readUInt32LE(i) === 0x06054b50) {
      const commentLen = zipBuf.readUInt16LE(i + 20);
      if (i + 22 + commentLen <= zipBuf.length) {
        eocdOffset = i;
        break;
      }
    }
  }
  if (eocdOffset < 0) {
    throw new Error("未找到 ZIP 中央目录结尾记录 (EOCD)");
  }

  const totalEntries = zipBuf.readUInt16LE(eocdOffset + 10);
  const cdOffset = zipBuf.readUInt32LE(eocdOffset + 16);
  if (totalEntries > 4000) {
    throw new Error(`文档内部条目数过多 (${totalEntries})，触发安全保护拦截`);
  }

  const extracted = new Map();
  let pos = cdOffset;
  let totalUncomp = 0;

  for (let idx = 0; idx < totalEntries && pos + 46 <= zipBuf.length; idx++) {
    if (zipBuf.readUInt32LE(pos) !== 0x02014b50) break;
    const method = zipBuf.readUInt16LE(pos + 10);
    const compSize = zipBuf.readUInt32LE(pos + 20);
    const uncompSize = zipBuf.readUInt32LE(pos + 24);
    const nameLen = zipBuf.readUInt16LE(pos + 28);
    const extraLen = zipBuf.readUInt16LE(pos + 30);
    const commentLen = zipBuf.readUInt16LE(pos + 32);
    const lfhOffset = zipBuf.readUInt32LE(pos + 42);
    const entryName = zipBuf.subarray(pos + 46, pos + 46 + nameLen).toString("utf8");
    pos += 46 + nameLen + extraLen + commentLen;

    if (!filterFn(entryName)) continue;
    if (extracted.size >= MAX_MATCHED_ENTRIES) break;
    if (uncompSize > MAX_SINGLE_ENTRY || totalUncomp + uncompSize > MAX_TOTAL_UNCOMP) {
      throw new Error("文档解压体积超出安全阈值 (防 Zip Bomb 保护)");
    }
    if (lfhOffset + 30 > zipBuf.length || zipBuf.readUInt32LE(lfhOffset) !== 0x04034b50) {
      continue;
    }

    const lfhNameLen = zipBuf.readUInt16LE(lfhOffset + 26);
    const lfhExtraLen = zipBuf.readUInt16LE(lfhOffset + 28);
    const dataStart = lfhOffset + 30 + lfhNameLen + lfhExtraLen;
    if (dataStart + compSize > zipBuf.length) continue;
    const compSlice = zipBuf.subarray(dataStart, dataStart + compSize);

    let outBuf;
    if (method === 0) {
      outBuf = compSlice;
    } else if (method === 8) {
      outBuf = zlib.inflateRawSync(compSlice, { maxOutputLength: MAX_SINGLE_ENTRY });
    } else {
      continue;
    }
    totalUncomp += outBuf.length;
    if (totalUncomp > MAX_TOTAL_UNCOMP) {
      throw new Error("文档累计解压体积超出安全阈值");
    }
    extracted.set(entryName, outBuf.toString("utf8"));
  }
  return extracted;
}

function excelColToIndex(cellRef) {
  const m = String(cellRef || "").match(/^([A-Z]+)/i);
  if (!m) return -1;
  let idx = 0;
  for (const ch of m[1].toUpperCase()) {
    idx = idx * 26 + (ch.charCodeAt(0) - 64);
  }
  return idx - 1;
}

const OFFICE_EXT_SET = new Set([".docx", ".xlsx", ".pptx"]);

function extractOfficeDocumentText(absPath, ext) {
  const MAX_OFFICE_FILE_BYTES = 16 * 1024 * 1024;
  const stat = fs.statSync(absPath);
  if (stat.size > MAX_OFFICE_FILE_BYTES) {
    throw new Error(`Office 文档体积 (${formatHumanSize(stat.size)}) 超过解析上限 (16 MB)`);
  }
  const zipBuf = fs.readFileSync(absPath);

  if (ext === ".docx") {
    const entries = extractZipEntriesSafe(
      zipBuf,
      (name) => name === "word/document.xml" || /^word\/(header|footer)\d*\.xml$/.test(name)
    );
    const docXml = entries.get("word/document.xml");
    if (!docXml) throw new Error("未在 .docx 中找到 word/document.xml");
    const text = decodeXmlEntities(
      docXml
        .replace(/<w:tab\b[^>]*\/>/g, "\t")
        .replace(/<w:(?:br|cr)\b[^>]*\/>/g, "\n")
        .replace(/<\/w:tc>/g, "\t")
        .replace(/<\/w:(?:p|tr)>/g, "\n")
        .replace(/<[^>]+>/g, "")
    )
      .replace(/[ \t]+\n/g, "\n")
      .replace(/\n{3,}/g, "\n\n")
      .trim();
    return { format: "docx", text };
  }

  if (ext === ".xlsx") {
    const entries = extractZipEntriesSafe(
      zipBuf,
      (name) =>
        name === "xl/sharedStrings.xml" ||
        name === "xl/workbook.xml" ||
        name === "xl/_rels/workbook.xml.rels" ||
        /^xl\/worksheets\/[^/]+\.xml$/.test(name)
    );
    const sharedStrings = [];
    const ssXml = entries.get("xl/sharedStrings.xml") || "";
    const siRegex = /<si\b[^>]*>([\s\S]*?)<\/si>/g;
    let siMatch;
    while ((siMatch = siRegex.exec(ssXml)) !== null) {
      const inner = decodeXmlEntities(siMatch[1].replace(/<[^>]+>/g, ""));
      sharedStrings.push(inner);
    }

    const relTargetById = new Map();
    const relsXml = entries.get("xl/_rels/workbook.xml.rels") || "";
    const relTagRegex = /<Relationship\b([^>]*?)\/?>/g;
    let relM;
    while ((relM = relTagRegex.exec(relsXml)) !== null) {
      const attrs = relM[1] || "";
      const idM = attrs.match(/\bId=(?:"([^"]*)"|'([^']*)')/);
      const tgtM = attrs.match(/\bTarget=(?:"([^"]*)"|'([^']*)')/);
      const rid = idM ? idM[1] ?? idM[2] : "";
      let tgt = tgtM ? tgtM[1] ?? tgtM[2] : "";
      if (rid && tgt) {
        tgt = tgt.replace(/^\/+/, "");
        if (!tgt.startsWith("xl/")) tgt = `xl/${tgt}`;
        relTargetById.set(rid, tgt);
      }
    }

    const orderedSheets = [];
    const wbXml = entries.get("xl/workbook.xml") || "";
    const shRegex = /<sheet\b([^>]*?)\/?>/g;
    let shMatch;
    while ((shMatch = shRegex.exec(wbXml)) !== null) {
      const attrs = shMatch[1] || "";
      const nameM = attrs.match(/\bname=(?:"([^"]*)"|'([^']*)')/);
      const ridM = attrs.match(/\b(?:r:id|id)=(?:"([^"]*)"|'([^']*)')/i);
      const sName = nameM ? decodeXmlEntities(nameM[1] ?? nameM[2]) : "";
      const rid = ridM ? ridM[1] ?? ridM[2] : "";
      const mappedKey = rid && relTargetById.has(rid) ? relTargetById.get(rid) : "";
      orderedSheets.push({ name: sName, key: mappedKey });
    }

    const fallbackKeys = Array.from(entries.keys())
      .filter((k) => /^xl\/worksheets\/[^/]+\.xml$/.test(k))
      .sort((a, b) => {
        const ma = a.match(/sheet(\d+)\.xml/i);
        const mb = b.match(/sheet(\d+)\.xml/i);
        if (ma && mb) return parseInt(ma[1], 10) - parseInt(mb[1], 10);
        return a.localeCompare(b);
      });

    const resolvedSheets = [];
    const usedKeys = new Set();
    orderedSheets.forEach((sh, idx) => {
      const key = sh.key && entries.has(sh.key) ? sh.key : fallbackKeys[idx] || "";
      if (key && entries.has(key) && !usedKeys.has(key)) {
        usedKeys.add(key);
        resolvedSheets.push({ key, title: sh.name || `Sheet${resolvedSheets.length + 1}` });
      }
    });
    for (const fk of fallbackKeys) {
      if (!usedKeys.has(fk)) {
        usedKeys.add(fk);
        resolvedSheets.push({ key: fk, title: `Sheet${resolvedSheets.length + 1}` });
      }
    }

    const outSections = [];
    resolvedSheets.forEach(({ key, title }, sIdx) => {
      const xml = entries.get(key) || "";
      const rowsOut = [`## [Sheet ${sIdx + 1}] ${title}`];
      const rowRegex = /<row\b[^>]*>([\s\S]*?)<\/row>/g;
      let rMatch;
      let rowCounter = 0;
      while ((rMatch = rowRegex.exec(xml)) !== null && rowCounter < 2000) {
        rowCounter++;
        const cells = [];
        const cellRegex = /<c\b([^>]*)(?:\/>|>([\s\S]*?)<\/c>)/g;
        let cMatch;
        while ((cMatch = cellRegex.exec(rMatch[1])) !== null) {
          const attrs = cMatch[1] || "";
          const inner = cMatch[2] || "";
          const refM = attrs.match(/\br="([A-Z]+\d+)"/i);
          const typeM = attrs.match(/\bt="([^"]+)"/);
          const cType = typeM ? typeM[1] : "";
          let val = "";
          if (cType === "inlineStr") {
            val = decodeXmlEntities(inner.replace(/<[^>]+>/g, ""));
          } else {
            const vM = inner.match(/<v\b[^>]*>([\s\S]*?)<\/v>/);
            const rawV = vM ? decodeXmlEntities(vM[1]) : "";
            if (cType === "s") {
              const sIdxNum = parseInt(rawV, 10);
              val = Number.isFinite(sIdxNum) && sharedStrings[sIdxNum] !== undefined ? sharedStrings[sIdxNum] : rawV;
            } else if (cType === "b") {
              val = rawV === "1" ? "TRUE" : "FALSE";
            } else {
              val = rawV;
            }
          }
          val = val.replace(/\r?\n/g, " ").trim();
          const colIdx = refM ? excelColToIndex(refM[1]) : cells.length;
          if (colIdx >= 0 && colIdx < 120) {
            while (cells.length < colIdx) cells.push("");
            cells[colIdx] = val;
          } else {
            cells.push(val);
          }
        }
        if (cells.some((c) => c !== "")) {
          rowsOut.push(cells.join("\t"));
        }
      }
      outSections.push(rowsOut.join("\n"));
    });
    return { format: "xlsx", text: outSections.join("\n\n").trim() };
  }

  if (ext === ".pptx") {
    const entries = extractZipEntriesSafe(zipBuf, (name) => /^ppt\/slides\/slide\d+\.xml$/.test(name));
    const slideKeys = Array.from(entries.keys()).sort((a, b) => {
      const na = parseInt(a.match(/slide(\d+)\.xml/)[1], 10);
      const nb = parseInt(b.match(/slide(\d+)\.xml/)[1], 10);
      return na - nb;
    });
    const slidesOut = [];
    for (const key of slideKeys) {
      const slideNo = key.match(/slide(\d+)\.xml/)[1];
      const xml = entries.get(key) || "";
      const slideText = decodeXmlEntities(
        xml
          .replace(/<a:br\b[^>]*\/>/g, "\n")
          .replace(/<\/a:p>/g, "\n")
          .replace(/<[^>]+>/g, "")
      )
        .split(/\r?\n/)
        .map((l) => l.trim())
        .filter(Boolean)
        .join("\n");
      slidesOut.push(`--- [Slide ${slideNo}] ---\n${slideText || "(空白页)"}`);
    }
    return { format: "pptx", text: slidesOut.join("\n\n").trim() };
  }

  throw new Error(`暂不支持的文档扩展名: ${ext}`);
}

function readTextOrOfficeUnified(absPath) {
  const ext = path.extname(absPath).toLowerCase();
  if (OFFICE_EXT_SET.has(ext)) {
    const extracted = extractOfficeDocumentText(absPath, ext);
    return { text: extracted.text, extractedFormat: extracted.format };
  }
  const stat = fs.statSync(absPath);
  if (stat.size > CONFIG.maxFileBytes) {
    throw new Error(
      `文件体积 (${stat.size} bytes) 超过全文读取上限 (${CONFIG.maxFileBytes} bytes)，如查看日志末尾请传入 tail_lines 参数`
    );
  }
  const buf = fs.readFileSync(absPath);
  const decoded = decodeTextBufferSafe(buf);
  if (decoded.isBinary) {
    throw new Error(
      "检测到二进制文件。若为图片/音频请改用 read_media_file 工具；read_file 仅支持文本文件与 .docx/.xlsx/.pptx 文档"
    );
  }
  return { text: decoded.text, extractedFormat: null };
}

function readTailLinesWindowSync(absPath, tailLinesCount) {
  const stat = fs.statSync(absPath);
  const windowBytes = Math.min(stat.size, CONFIG.maxFileBytes);
  if (windowBytes === 0) {
    return { lines: [], startLine: 1, totalKnown: true, totalLines: 0 };
  }
  const startOffset = stat.size - windowBytes;
  const buf = Buffer.allocUnsafe(windowBytes);
  const fd = fs.openSync(absPath, "r");
  try {
    fs.readSync(fd, buf, 0, windowBytes, startOffset);
  } finally {
    fs.closeSync(fd);
  }
  let text = "";
  if (startOffset === 0) {
    const decoded = decodeTextBufferSafe(buf);
    if (decoded.isBinary) {
      throw new Error("检测到二进制文件，无法按文本行读取尾部");
    }
    text = decoded.text;
  } else {
    if (buf.includes(0)) {
      throw new Error("检测到二进制文件，无法按文本行读取尾部");
    }
    text = buf.toString("utf8");
    // 丢弃截断在半截的第一行（同时消除 UTF-8 多字节字符被窗口切开产生的首字符替换符），保证每一行完整
    const firstNl = text.indexOf("\n");
    if (firstNl >= 0) {
      text = text.slice(firstNl + 1);
    } else {
      text = text.replace(/^\uFFFD+/, "");
    }
  }
  // 日志文件末尾通常带换行符：剥离末尾单个空行结尾，使 tail_lines: N 返回真实的最后 N 行内容
  text = text.replace(/\r?\n$/, "");
  if (text === "") {
    return { lines: [], startLine: 1, totalKnown: startOffset === 0, totalLines: 0 };
  }
  const allWindowLines = text.split(/\r?\n/);
  const take = Math.min(allWindowLines.length, Math.max(1, Math.min(2000, tailLinesCount)));
  const sliced = allWindowLines.slice(allWindowLines.length - take);
  return {
    lines: sliced,
    totalKnown: startOffset === 0,
    totalLines: startOffset === 0 ? allWindowLines.length : null,
    startLine: startOffset === 0 ? allWindowLines.length - sliced.length + 1 : null,
  };
}

function parseJpegDimensions(buf) {
  let offset = 2;
  while (offset + 9 < buf.length) {
    if (buf[offset] !== 0xff) {
      offset++;
      continue;
    }
    const marker = buf[offset + 1];
    if (marker === 0xff) {
      offset++;
      continue;
    }
    if (marker === 0xd8 || marker === 0xd9 || (marker >= 0xd0 && marker <= 0xd7)) {
      offset += 2;
      continue;
    }
    const segLen = buf.readUInt16BE(offset + 2);
    if (segLen < 2 || offset + 2 + segLen > buf.length) break;
    if (
      (marker >= 0xc0 && marker <= 0xc3) ||
      (marker >= 0xc5 && marker <= 0xc7) ||
      (marker >= 0xc9 && marker <= 0xcb) ||
      (marker >= 0xcd && marker <= 0xcf)
    ) {
      const height = buf.readUInt16BE(offset + 5);
      const width = buf.readUInt16BE(offset + 7);
      return { width, height };
    }
    offset += 2 + segLen;
  }
  return null;
}

function detectMediaFileMetadata(buf, ext) {
  // PNG: 89 50 4E 47 0D 0A 1A 0A
  if (
    buf.length >= 24 &&
    buf[0] === 0x89 &&
    buf[1] === 0x50 &&
    buf[2] === 0x4e &&
    buf[3] === 0x47
  ) {
    return {
      kind: "image",
      mimeType: "image/png",
      dimensions: { width: buf.readUInt32BE(16), height: buf.readUInt32BE(20) },
    };
  }
  // JPEG: FF D8 FF
  if (buf.length >= 4 && buf[0] === 0xff && buf[1] === 0xd8 && buf[2] === 0xff) {
    return {
      kind: "image",
      mimeType: "image/jpeg",
      dimensions: parseJpegDimensions(buf),
    };
  }
  // GIF: GIF87a / GIF89a
  if (
    buf.length >= 10 &&
    buf[0] === 0x47 &&
    buf[1] === 0x49 &&
    buf[2] === 0x46 &&
    buf[3] === 0x38
  ) {
    return {
      kind: "image",
      mimeType: "image/gif",
      dimensions: { width: buf.readUInt16LE(6), height: buf.readUInt16LE(8) },
    };
  }
  // RIFF (WEBP or WAV)
  if (buf.length >= 16 && buf.subarray(0, 4).toString("ascii") === "RIFF") {
    const fourCC = buf.subarray(8, 12).toString("ascii");
    if (fourCC === "WEBP") {
      return { kind: "image", mimeType: "image/webp", dimensions: null };
    }
    if (fourCC === "WAVE") {
      return { kind: "audio", mimeType: "audio/wav", dimensions: null };
    }
  }
  // BMP: 42 4D
  if (buf.length >= 26 && buf[0] === 0x42 && buf[1] === 0x4d && ext === ".bmp") {
    return {
      kind: "image",
      mimeType: "image/bmp",
      dimensions: {
        width: Math.abs(buf.readInt32LE(18)),
        height: Math.abs(buf.readInt32LE(22)),
      },
    };
  }
  // OGG: OggS
  if (buf.length >= 4 && buf.subarray(0, 4).toString("ascii") === "OggS") {
    return { kind: "audio", mimeType: "audio/ogg", dimensions: null };
  }
  // MP3: ID3 or MPEG sync frame
  if (
    ext === ".mp3" &&
    buf.length >= 4 &&
    (buf.subarray(0, 3).toString("ascii") === "ID3" ||
      (buf[0] === 0xff && (buf[1] & 0xe0) === 0xe0))
  ) {
    return { kind: "audio", mimeType: "audio/mpeg", dimensions: null };
  }
  return null;
}

function globToSafeRegExp(pattern) {
  const raw = String(pattern || "").trim();
  if (!raw || raw.length > 160) {
    throw new Error("无效的 file_pattern 通配符");
  }
  let rx = "^";
  for (let i = 0; i < raw.length; i++) {
    const ch = raw[i];
    if (ch === "*") {
      if (raw[i + 1] === "*") {
        rx += ".*";
        i++;
      } else {
        rx += "[^/\\\\]*";
      }
    } else if (ch === "?") {
      rx += "[^/\\\\]";
    } else if (ch === "{") {
      const close = raw.indexOf("}", i + 1);
      if (close > i + 1) {
        const alts = raw
          .slice(i + 1, close)
          .split(",")
          .map((s) => s.trim().replace(/[.*+?^${}()|[\]\\]/g, "\\$&"))
          .filter(Boolean);
        rx += alts.length > 0 ? `(?:${alts.join("|")})` : "";
        i = close;
      } else {
        rx += "\\{";
      }
    } else if ("/+?.^$|()[]\\".includes(ch)) {
      rx += ch === "/" || ch === "\\" ? "[/\\\\]" : `\\${ch}`;
    } else {
      rx += ch;
    }
  }
  rx += "$";
  return new RegExp(rx, "i");
}

function applySingleEditWithEolFallback(currentText, searchStr, replaceStr, replaceAll, stepLabel = "") {
  if (!searchStr) {
    throw new Error(`${stepLabel}target 不能为空字符串`);
  }

  let effSearch = searchStr;
  let effReplace = replaceStr;
  let eolNormalized = false;

  let parts = currentText.split(effSearch);
  let occurrences = parts.length - 1;

  // 若字面精确匹配为 0 处，自动尝试 CRLF / LF 行尾归一化容错匹配（保持原文件换行符风格不变）
  if (occurrences === 0 && (currentText.includes("\r\n") || searchStr.includes("\n"))) {
    const fileEol = currentText.includes("\r\n") ? "\r\n" : "\n";
    const normSearch = searchStr.replace(/\r?\n/g, fileEol);
    if (normSearch !== searchStr) {
      const normParts = currentText.split(normSearch);
      if (normParts.length - 1 > 0) {
        effSearch = normSearch;
        effReplace = replaceStr.replace(/\r?\n/g, fileEol);
        parts = normParts;
        occurrences = normParts.length - 1;
        eolNormalized = true;
      }
    }
  }

  if (occurrences === 0) {
    throw new Error(`${stepLabel}未在文件中找到匹配的 target 文本，请先使用 read_file 核对最新内容`);
  }
  if (occurrences > 1 && !replaceAll) {
    throw new Error(
      `${stepLabel}找到 ${occurrences} 处匹配。请提供更长的上下文使 target 唯一，或设置 replace_all: true`
    );
  }

  const updated = replaceAll
    ? parts.join(effReplace)
    : currentText.replace(effSearch, () => effReplace);

  return {
    updated,
    replacements: replaceAll ? occurrences : 1,
    eolNormalized,
  };
}

function renderUnifiedDiffString(diffObj, leftLabel, rightLabel, maxLines = 120) {
  if (!diffObj || !Array.isArray(diffObj.lines) || diffObj.lines.length === 0) {
    return "(无文本差异)";
  }
  const out = [`--- ${leftLabel}`, `+++ ${rightLabel}`];
  const slice = diffObj.lines.slice(0, maxLines);
  for (const l of slice) {
    if (l.type === "hunk") out.push(l.text);
    else if (l.type === "add") out.push(`+${l.text}`);
    else if (l.type === "del") out.push(`-${l.text}`);
    else out.push(` ${l.text}`);
  }
  if (diffObj.truncated || diffObj.lines.length > maxLines) {
    out.push("... (差异预览已截断)");
  }
  return out.join("\n");
}

const PANEL_RESOURCE_URI = "ui://local-fs/panel.html";

function getPanelSnapshot(focusApprovalId = "", includeLocalSecretInfo = false) {
  const now = Date.now();
  for (const [id, item] of pendingApprovals.entries()) {
    if (item.status === "pending" && item.expiresAt <= now) {
      item.status = "expired";
      pendingApprovals.delete(id);
    }
  }
  const pendingList = Array.from(pendingApprovals.values())
    .filter((a) => a.status === "pending")
    .sort((a, b) => b.createdAt - a.createdAt);

  return {
    permissionMode: currentPermissionMode,
    modes: Object.values(PERMISSION_MODES),
    workspaceDir: WORKSPACE_REAL,
    recentWorkspaces: recentWorkspaces.slice(0, MAX_WORKSPACE_HISTORY),
    trustedDirs: Array.from(trustedDirs.values()),
    pendingApprovals: pendingList,
    focusApprovalId: focusApprovalId || (pendingList[0]?.id ?? ""),
    undoableCount: recentSnapshots.filter((s) => !s.reverted).length,
    latestUndoable: (() => {
      const latest = recentSnapshots.find((s) => !s.reverted);
      return latest
        ? {
            id: latest.id,
            time: latest.time,
            tool: latest.tool,
            displayPath: latest.displayPath,
          }
        : null;
    })(),
    recentSnapshots: recentSnapshots.slice(0, 15).map((s) => ({
      id: s.id,
      time: s.time,
      tool: s.tool,
      displayPath: s.displayPath,
      ...(s.sourceDisplayPath ? { sourceDisplayPath: s.sourceDisplayPath } : {}),
      existedBefore: Boolean(s.existedBefore),
      reverted: Boolean(s.reverted),
    })),
    recentLogs: auditLogs.slice(0, 12),
    runtime: getRuntimeTelemetrySnapshot(),
    ...(includeLocalSecretInfo
      ? {
          localAuthInfo: {
            publicMcpUrl: `${CONFIG.publicOrigin}/mcp`,
            activePin,
            pinLocked: pinFailedAttempts >= MAX_PIN_ATTEMPTS,
          },
        }
      : {}),
  };
}

function applyUserControlDecision(params) {
  const action = String(params.action || "");

  if (action === "get_state") {
    return {
      ok: true,
      message: "状态已同步",
      snapshot: getPanelSnapshot(params.approval_id || ""),
    };
  }

  if (action === "popup_panel") {
    notifyOverlay("show_panel", params.approval_id || "");
    return {
      ok: true,
      message: "已在输入框上方弹出选项卡",
      snapshot: getPanelSnapshot(params.approval_id || ""),
    };
  }

  if (action === "set_mode") {
    const mode = String(params.mode || "");
    if (!PERMISSION_MODES[mode]) {
      throw new Error(`无效的权限模式: ${mode}`);
    }
    currentPermissionMode = mode;
    persistPolicyState();
    pushAuditLog({
      type: "mode_changed",
      mode,
      label: PERMISSION_MODES[mode].label,
    });
    console.log(`[权限切换] 用户已将权限档位切换为: ${PERMISSION_MODES[mode].label} (${mode})`);
    if (mode === "full_access") {
      // 切为「完全放行」时自动放行当前挂起中的常规审批项
      for (const [apId, apItem] of pendingApprovals.entries()) {
        if (apItem.status === "pending") {
          apItem.status = "approved";
          pendingApprovals.delete(apId);
          resolveApprovalWaiters(apId, "approved");
        }
      }
    }
    notifyOverlay("sync");
    return {
      ok: true,
      message: `已切换为「${PERMISSION_MODES[mode].label}」`,
      snapshot: getPanelSnapshot(),
    };
  }

  if (action === "approve_once" || action === "approve_dir" || action === "deny") {
    const approvalId = String(params.approval_id || "");
    const item = pendingApprovals.get(approvalId);
    if (!item || item.status !== "pending" || item.expiresAt <= Date.now()) {
      throw new Error(`审批单不存在或已过期 (${approvalId})`);
    }

    if (action === "deny") {
      item.status = "denied";
      pendingApprovals.delete(approvalId);
      pushAuditLog({
        type: "approval_denied",
        id: approvalId,
        tool: item.toolName,
        path: item.targetPath,
      });
      console.log(`[审批拒绝] 用户拒绝了 #${approvalId} (${item.targetPath})`);
      resolveApprovalWaiters(approvalId, "denied");
      notifyOverlay("sync");
      return {
        ok: true,
        decision: "denied",
        approval: item,
        message: `已拒绝访问: ${item.targetPath}`,
        snapshot: getPanelSnapshot(),
      };
    }

    // 非普通文件路径的虚拟审批项（如 run_command 命令执行、global_memory 全局记忆写入）：
    // 跳过路径红线二次校验，且不提供“信任目录”升级
    const isVirtualApproval =
      item.kind === "run_command" ||
      item.toolName === "run_command" ||
      item.kind === "global_memory";
    const effectiveAction =
      action === "approve_dir" && isVirtualApproval ? "approve_once" : action;

    if (!isVirtualApproval) {
      assertNotHardBlocked(item.targetPath, item.targetPath, item.targetPath, item.isWrite);
    }

    item.status = "approved";
    pendingApprovals.delete(approvalId);

    // 发放通行证（写操作严格限 1 次 / 5 分钟内有效；读操作允许 5 分钟内最多 5 次分段读取）
    const grantId = crypto.randomUUID();
    setBoundedMap(
      oneTimeGrants,
      grantId,
      {
        normPath: item.normTarget,
        allowWrite: item.isWrite,
        remainingUses: item.isWrite ? 1 : 5,
        expiresAt: Date.now() + 5 * 60 * 1000,
      },
      200
    );

    if (effectiveAction === "approve_dir") {
      const rawDirCandidate = item.parentDir ? path.resolve(item.parentDir) : WORKSPACE_REAL;
      const { realProbe, effectiveTarget: dirToTrust } = resolveRealTargetPath(rawDirCandidate);
      assertNotHardBlocked(dirToTrust, dirToTrust, realProbe, false);
      assertNotHardBlocked(dirToTrust, dirToTrust, dirToTrust, false);
      const normDir = path.resolve(dirToTrust).toLowerCase();
      setBoundedMap(
        trustedDirs,
        normDir,
        { path: dirToTrust, addedAt: new Date().toISOString() },
        50
      );
      pushAuditLog({
        type: "trusted_dir_added",
        id: approvalId,
        path: dirToTrust,
      });
      console.log(`[目录信任] 用户已批准并信任目录: ${dirToTrust}`);
    } else {
      pushAuditLog({
        type: "approval_granted_once",
        id: approvalId,
        tool: item.toolName,
        path: item.targetPath,
      });
      console.log(`[单次放行] 用户已批准 #${approvalId} (${item.toolName} -> ${item.targetPath})`);
    }

    resolveApprovalWaiters(approvalId, "approved");
    notifyOverlay("sync");
    return {
      ok: true,
      decision: effectiveAction,
      approval: item,
      message:
        effectiveAction === "approve_dir"
          ? `已信任目录 ${item.parentDir} 并放行本次操作`
          : `已单次放行: ${item.targetPath}`,
      snapshot: getPanelSnapshot(),
    };
  }

  if (action === "revoke_trusted_dir") {
    const dir = String(params.dir || "");
    const norm = path.resolve(dir).toLowerCase();
    trustedDirs.delete(norm);
    pushAuditLog({ type: "trusted_dir_revoked", path: dir });
    return {
      ok: true,
      message: `已移除信任目录: ${dir}`,
      snapshot: getPanelSnapshot(),
    };
  }

  throw new Error(`未知的控制动作: ${action}`);
}

// ============================================================
// 4.5 Command Execution Layer (run_command: PowerShell / Git)
// ============================================================
const RUN_COMMAND_DEFAULT_TIMEOUT_MS = 60_000;
const RUN_COMMAND_MAX_TIMEOUT_MS = 300_000;
const RUN_COMMAND_MAX_OUTPUT_BYTES = 200 * 1024;
const RUN_COMMAND_MAX_COMMAND_CHARS = 2000;

// 一条 shell 命令天然可以绕过文件层硬禁区，因此这里对「本服务源码目录 + .data 凭据」单独设防
const RUN_COMMAND_PROTECTED_DIRS = [SERVER_REAL_DIR, DATA_DIR];

function assertCommandNotSelfDestructive(command, cwdAbs) {
  const lowerCmd = String(command || "").toLowerCase();
  for (const dir of RUN_COMMAND_PROTECTED_DIRS) {
    const lowerDir = path.resolve(dir).toLowerCase();
    if (lowerCmd.includes(lowerDir) || lowerCmd.includes(dir.toLowerCase().replace(/\\/g, "/"))) {
      throw new Error(
        `安全拒绝：命令中出现了受保护路径 (${dir})。本服务源码与 .data 加密凭据不允许通过 run_command 操作，请改用文件工具或手动执行`
      );
    }
    if (cwdAbs && isInsideDir(cwdAbs, dir)) {
      throw new Error(`安全拒绝：工作目录 ${cwdAbs} 位于受保护区域，请更换 cwd`);
    }
  }
}

// Git 模式不经过任何 shell，参数按空白切分（支持双/单引号包裹），避免 cmd 解析带来的管道注入
function splitGitArgs(raw) {
  const tokens = [];
  let cur = "";
  let quote = null;
  for (const ch of String(raw || "")) {
    if (quote) {
      if (ch === quote) quote = null;
      else cur += ch;
      continue;
    }
    if (ch === '"' || ch === "'") {
      quote = ch;
      continue;
    }
    if (ch === " " || ch === "\t" || ch === "\r" || ch === "\n") {
      if (cur) {
        tokens.push(cur);
        cur = "";
      }
      continue;
    }
    cur += ch;
  }
  if (cur) tokens.push(cur);
  return tokens;
}

function trimCommandOutput(text) {
  const raw = String(text || "");
  if (Buffer.byteLength(raw, "utf8") <= RUN_COMMAND_MAX_OUTPUT_BYTES) {
    return { text: raw, truncated: false };
  }
  const buf = Buffer.from(raw, "utf8");
  return {
    text: `${buf.subarray(0, RUN_COMMAND_MAX_OUTPUT_BYTES).toString("utf8")}\n...[输出超出 ${RUN_COMMAND_MAX_OUTPUT_BYTES} bytes，已截断]`,
    truncated: true,
  };
}

function executeShellCommand({ command, shell, cwdAbs, timeoutMs, onOutputChunk = null }) {
  const startedAt = Date.now();
  let file;
  let argv;

  if (shell === "git") {
    file = "git.exe";
    argv = ["-c", "core.quotepath=false", ...splitGitArgs(command)];
  } else {
    file = "powershell.exe";
    argv = [
      "-NoLogo",
      "-NoProfile",
      "-NonInteractive",
      "-ExecutionPolicy",
      "Bypass",
      "-Command",
      `$ErrorActionPreference = 'Continue'; [Console]::OutputEncoding = [System.Text.Encoding]::UTF8; $OutputEncoding = [System.Text.Encoding]::UTF8; ${command}`,
    ];
  }

  return new Promise((resolve) => {
    let stdout = "";
    let stderr = "";
    let stdoutBytes = 0;
    let stderrBytes = 0;
    let timedOut = false;
    let overflowed = false;
    let settled = false;
    let killTimer = null;

    let child;
    try {
      child = spawn(file, argv, {
        cwd: cwdAbs,
        windowsHide: true,
        stdio: ["ignore", "pipe", "pipe"],
      });
    } catch (err) {
      resolve({
        file,
        stdout: "",
        stderr:
          err?.code === "ENOENT"
            ? shell === "git"
              ? "未找到 git.exe：请确认已安装 Git 并已加入 PATH（可用 shell='powershell' 执行 'git --version' 进一步排查）"
              : "未找到 powershell.exe：请确认当前系统可用 Windows PowerShell"
            : String(err?.message || err),
        exitCode: 1,
        timedOut: false,
        overflowed: false,
        durationMs: Date.now() - startedAt,
      });
      return;
    }

    const finish = (code, err = null) => {
      if (settled) return;
      settled = true;
      clearTimeout(timeoutTimer);
      if (killTimer) clearTimeout(killTimer);

      let exitCode = typeof code === "number" ? code : 1;
      if (overflowed) {
        exitCode = 0;
        if (!stderr) {
          stderr = `输出超过 ${RUN_COMMAND_MAX_OUTPUT_BYTES} bytes 读取上限，已截断处理`;
        }
      }
      if (err?.code === "ENOENT") {
        stderr =
          shell === "git"
            ? "未找到 git.exe：请确认已安装 Git 并已加入 PATH（可用 shell='powershell' 执行 'git --version' 进一步排查）"
            : "未找到 powershell.exe：请确认当前系统可用 Windows PowerShell";
      } else if (err && !stderr && !timedOut && !overflowed && err?.message) {
        stderr = String(err.message);
      }

      resolve({
        file,
        stdout,
        stderr,
        exitCode: timedOut ? 124 : exitCode,
        timedOut,
        overflowed,
        durationMs: Date.now() - startedAt,
      });
    };

    const timeoutTimer = setTimeout(() => {
      timedOut = true;
      try {
        child.kill();
      } catch {}
      killTimer = setTimeout(() => {
        try {
          if (child.pid) {
            spawn("taskkill.exe", ["/PID", String(child.pid), "/T", "/F"], {
              windowsHide: true,
              stdio: "ignore",
            });
          }
        } catch {}
      }, 1000);
      if (typeof killTimer.unref === "function") killTimer.unref();
    }, timeoutMs);
    if (typeof timeoutTimer.unref === "function") timeoutTimer.unref();

    const appendChunk = (chunk, isErr) => {
      const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk), "utf8");
      const currentBytes = isErr ? stderrBytes : stdoutBytes;
      if (currentBytes >= RUN_COMMAND_MAX_OUTPUT_BYTES) {
        overflowed = true;
        return;
      }
      const remaining = RUN_COMMAND_MAX_OUTPUT_BYTES - currentBytes;
      const slice = buf.length > remaining ? buf.subarray(0, remaining) : buf;
      if (buf.length > remaining) overflowed = true;
      if (isErr) {
        stderrBytes += slice.length;
        stderr += slice.toString("utf8");
      } else {
        stdoutBytes += slice.length;
        stdout += slice.toString("utf8");
      }
      if (typeof onOutputChunk === "function") {
        try {
          onOutputChunk(stdoutBytes + stderrBytes);
        } catch {}
      }
    };

    child.stdout?.on("data", (chunk) => appendChunk(chunk, false));
    child.stderr?.on("data", (chunk) => appendChunk(chunk, true));
    child.on("error", (err) => finish(1, err));
    child.on("close", (code) => finish(code));
  });
}

// ============================================================
// 5. Gemini-Compatible MCP Tool Definitions
// ============================================================
// 注意：为 100% 兼容所有 Gemini FunctionDeclaration 解析器，
// inputSchema 仅使用标准 OpenAPI 3.0 / JSON Schema 核心交集字段，
// 不包含易引发部分客户端报错的 additionalProperties 与 default，
// 参数白名单与默认值在服务端严格执行。
const TOOLS = [
  {
    name: "open_permission_panel",
    title: "文件权限与审批面板",
    description:
      "在客户端界面打开交互式「本地文件权限控制面板」，包含【只读模式 / 自主处理 / 完全放行】三个切换选项卡，以及跨工作区或写操作的实时审批按钮。当用户想查看/切换权限档位，或任何文件操作提示需要审批时，请立即调用此工具。",
    inputSchema: {
      type: "object",
      properties: {
        approval_id: {
          type: "string",
          description: "可选，需要高亮展示的待审批单号（如 APR-XXXXXX）。",
        },
      },
    },
    annotations: {
      title: "打开权限与审批面板",
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
    _meta: {
      ui: {
        resourceUri: PANEL_RESOURCE_URI,
        visibility: ["model", "app"],
      },
    },
  },
  {
    name: "get_workspace_info",
    title: "查看工作区信息",
    description: "获取当前授权的默认本地工作区目录、当前三档权限模式状态与安全限制说明。",
    inputSchema: {
      type: "object",
      properties: {},
    },
    annotations: {
      title: "查看工作区信息",
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "list_directory",
    title: "列出目录内容",
    description: "列出指定目录的文件和子文件夹。path 默认为 '.'（主工作区根目录），recursive 默认为 false。",
    inputSchema: {
      type: "object",
      properties: {
        path: {
          type: "string",
          description: "相对主工作区的路径或本机绝对路径（省略时默认为 '.'）。",
        },
        recursive: {
          type: "boolean",
          description: "是否递归列出子目录（省略时默认为 false，最多返回 300 条）。",
        },
      },
    },
    annotations: {
      title: "列出目录内容",
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "read_file",
    title: "读取文本或 Office 文档",
    description:
      "读取 UTF-8 文本文件以及 Office 文档 (.docx / .xlsx / .pptx) 的结构化文本内容。支持按 start_line / end_line 分页读取，也支持传入 tail_lines 秒读超大日志文件的末尾 N 行（查看图片/音频请改用 read_media_file）。",
    inputSchema: {
      type: "object",
      properties: {
        path: {
          type: "string",
          description: "文件相对路径或绝对路径。",
        },
        start_line: {
          type: "integer",
          description: "起始行号（从 1 开始，可选）。",
          minimum: 1,
        },
        end_line: {
          type: "integer",
          description: "结束行号（包含该行，可选）。",
          minimum: 1,
        },
        tail_lines: {
          type: "integer",
          description: "可选，仅读取文件末尾最后 N 行（1-2000，适合快速查看大日志文件最新输出）。",
          minimum: 1,
          maximum: 2000,
        },
      },
      required: ["path"],
    },
    annotations: {
      title: "读取文本或 Office 文档",
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "read_multiple_files",
    title: "批量读取多个文件",
    description:
      "在单次调用中同时读取多个文本或 Office (.docx/.xlsx/.pptx) 文件（最多 20 个），大幅减少多轮网络往返耗时。单个文件读取失败不会中断其余文件。",
    inputSchema: {
      type: "object",
      properties: {
        paths: {
          type: "array",
          description: "要批量读取的文件路径数组（1-20 个）。",
          items: {
            type: "string",
          },
        },
        max_lines_per_file: {
          type: "integer",
          description: "可选，每个文件最多返回的行数上限（10-2000，省略时默认 400）。",
          minimum: 10,
          maximum: 2000,
        },
      },
      required: ["paths"],
    },
    annotations: {
      title: "批量读取多个文件",
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "read_media_file",
    title: "读取图片或音频文件",
    description:
      "读取本地图片 (.png/.jpg/.jpeg/.gif/.webp/.bmp) 或音频 (.wav/.mp3/.ogg) 并以 MCP 原生多模态内容块返回（上限 4MB），让 Gemini 视觉能力直接查看本地截图或设计稿。",
    inputSchema: {
      type: "object",
      properties: {
        path: {
          type: "string",
          description: "媒体文件相对路径或绝对路径。",
        },
      },
      required: ["path"],
    },
    annotations: {
      title: "读取图片或音频",
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "get_file_info",
    title: "获取文件元数据与哈希",
    description:
      "查看文件或目录的详细属性（大小、创建/修改时间、只读状态、文本总行数与换行格式，以及 SHA-256 校验和）。",
    inputSchema: {
      type: "object",
      properties: {
        path: {
          type: "string",
          description: "目标文件或目录路径。",
        },
        include_hash: {
          type: "boolean",
          description: "是否计算文件的 SHA-256 哈希值（省略时默认 true，仅对 <=50MB 普通文件计算）。",
        },
      },
      required: ["path"],
    },
    annotations: {
      title: "获取文件元数据与哈希",
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "write_file",
    title: "新建或写入文件",
    description: "创建新文件或覆盖/追加已有文本文件（修改已有文件前自动加密备份）。append 默认为 false。",
    inputSchema: {
      type: "object",
      properties: {
        path: {
          type: "string",
          description: "目标文件路径。",
        },
        content: {
          type: "string",
          description: "要写入的文本内容。",
        },
        append: {
          type: "boolean",
          description: "是否追加到文件末尾（省略时默认 false 表示覆盖或新建）。",
        },
      },
      required: ["path", "content"],
    },
    annotations: {
      title: "新建或写入文件",
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: false,
      openWorldHint: false,
    },
  },
  {
    name: "edit_file",
    title: "局部编辑文件",
    description:
      "对已有文本文件进行精确片段替换（修改前自动备份并支持 CRLF/LF 行尾自动容错对齐）。既可传单组 target + replacement，也可传 edits 数组一次性完成多处修改；设 dry_run: true 可仅预览 Unified Diff 而不实际落盘。",
    inputSchema: {
      type: "object",
      properties: {
        path: {
          type: "string",
          description: "要修改的文件路径。",
        },
        target: {
          type: "string",
          description: "单次替换模式下需要被替换的原始文本片段（使用 edits 数组时可省略）。",
        },
        replacement: {
          type: "string",
          description: "单次替换模式下的新文本（使用 edits 数组时可省略）。",
        },
        replace_all: {
          type: "boolean",
          description: "是否替换所有匹配项（省略时默认 false，仅在唯一匹配时替换）。",
        },
        edits: {
          type: "array",
          description: "可选，单文件多处顺序替换列表；每项包含 target、replacement 与可选 replace_all。",
          items: {
            type: "object",
            properties: {
              target: {
                type: "string",
                description: "需要被替换的原始文本片段。",
              },
              replacement: {
                type: "string",
                description: "替换后的新文本。",
              },
              replace_all: {
                type: "boolean",
                description: "是否替换该片段的所有匹配项。",
              },
            },
            required: ["target", "replacement"],
          },
        },
        dry_run: {
          type: "boolean",
          description: "设为 true 时仅计算并返回 Unified Diff 预览，不修改磁盘文件。",
        },
      },
      required: ["path"],
    },
    annotations: {
      title: "局部编辑文件",
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: false,
      openWorldHint: false,
    },
  },
  {
    name: "create_directory",
    title: "新建文件夹",
    description: "递归创建新文件夹（父目录不存在时自动一并创建，目录已存在时幂等成功）。",
    inputSchema: {
      type: "object",
      properties: {
        path: {
          type: "string",
          description: "要创建的文件夹路径。",
        },
      },
      required: ["path"],
    },
    annotations: {
      title: "新建文件夹",
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "move_file",
    title: "移动、重命名或复制文件",
    description:
      "移动、重命名文件/文件夹，或设置 copy: true 复制文件。默认 overwrite 为 false 防止误覆盖；文件移动/复制会自动记录快照，支持通过 undo_file_change 一键撤销。",
    inputSchema: {
      type: "object",
      properties: {
        source_path: {
          type: "string",
          description: "源文件或目录路径。",
        },
        destination_path: {
          type: "string",
          description: "目标文件或目录路径。",
        },
        copy: {
          type: "boolean",
          description: "设为 true 时复制文件保留原件；省略或 false 时移动/重命名。",
        },
        overwrite: {
          type: "boolean",
          description: "目标文件已存在时是否允许覆盖（默认 false；允许覆盖时会自动先备份原目标文件）。",
        },
      },
      required: ["source_path", "destination_path"],
    },
    annotations: {
      title: "移动、重命名或复制",
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: false,
      openWorldHint: false,
    },
  },
  {
    name: "delete_file",
    title: "移入安全回收站",
    description: "安全删除文件（不会永久销毁，实际移动到受保护的隔离回收站，可随时撤销恢复）。",
    inputSchema: {
      type: "object",
      properties: {
        path: {
          type: "string",
          description: "要删除的文件路径。",
        },
      },
      required: ["path"],
    },
    annotations: {
      title: "删除文件（移入回收站）",
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: false,
      openWorldHint: false,
    },
  },
  {
    name: "compare_files",
    title: "对比两个文件差异",
    description: "对比两个文本或 Office 文档的行级 Unified Diff 差异，并统计新增/删除行数。",
    inputSchema: {
      type: "object",
      properties: {
        left_path: {
          type: "string",
          description: "左侧（基准/旧版）文件路径。",
        },
        right_path: {
          type: "string",
          description: "右侧（对比/新版）文件路径。",
        },
        context_lines: {
          type: "integer",
          description: "差异块上下保留的上下文行数（0-10，默认 3）。",
          minimum: 0,
          maximum: 10,
        },
      },
      required: ["left_path", "right_path"],
    },
    annotations: {
      title: "对比文件差异",
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "search_files",
    title: "搜索文件名或代码内容",
    description:
      "在指定目录内按文件名或文本内容递归搜索。支持 file_pattern 通配符过滤（如 '*.ts'、'*.{js,mjs}'）、is_regex 正则匹配、case_sensitive 区分大小写与 context_lines 上下文行展示。",
    inputSchema: {
      type: "object",
      properties: {
        query: {
          type: "string",
          description: "搜索关键词或正则表达式。",
        },
        path: {
          type: "string",
          description: "搜索起始目录（省略时默认为 '.'）。",
        },
        mode: {
          type: "string",
          enum: ["name", "content"],
          description: "搜索模式：'name' 按文件名，'content' 按文本内容（默认 'content'）。",
        },
        file_pattern: {
          type: "string",
          description: "可选，按文件名通配符过滤（如 '*.py'、'*.{ts,tsx}'）。",
        },
        is_regex: {
          type: "boolean",
          description: "是否将 query 作为正则表达式匹配（默认 false）。",
        },
        case_sensitive: {
          type: "boolean",
          description: "是否区分大小写（默认 false）。",
        },
        context_lines: {
          type: "integer",
          description: "内容搜索命中时附带前后各 N 行上下文（0-3，默认 0）。",
          minimum: 0,
          maximum: 3,
        },
      },
      required: ["query"],
    },
    annotations: {
      title: "搜索文件",
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "run_command",
    title: "执行本机命令",
    description:
      "在本机执行 PowerShell 命令或 Git 命令，返回退出码、stdout、stderr 与耗时。shell 默认为 'powershell'（可执行任意 PowerShell 语句）；传 'git' 时以无 shell 方式直接调用 git.exe。cwd 默认为主工作区根目录。超时默认 60 秒（最长 300 秒），输出超过 200KB 自动截断。非「完全放行」档位下，每次执行都会在用户输入框上方弹出审批卡片，用户点击放行后才会真正运行。",
    inputSchema: {
      type: "object",
      properties: {
        command: {
          type: "string",
          description: "要执行的命令文本：PowerShell 语句，或 Git 子命令（如 'git status -sb'）。",
        },
        shell: {
          type: "string",
          enum: ["powershell", "git"],
          description: "执行通道：'powershell'（省略时默认）或 'git'。",
        },
        cwd: {
          type: "string",
          description: "工作目录，相对路径以主工作区为基准（省略时默认主工作区根目录）。",
        },
        timeout_ms: {
          type: "integer",
          description: "超时毫秒数，取值 1000-300000，省略时默认 60000。",
          minimum: 1000,
          maximum: 300000,
        },
      },
      required: ["command"],
    },
    annotations: {
      title: "执行本机命令",
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: false,
      openWorldHint: true,
    },
  },
  {
    name: "get_directory_tree",
    title: "获取项目目录树",
    description:
      "以紧凑树形结构返回工作区或指定目录的文件概览，自动忽略 node_modules、.git、.venv、dist 等噪音目录，适合快速摸清项目整体结构。",
    inputSchema: {
      type: "object",
      properties: {
        path: {
          type: "string",
          description: "起始目录，相对路径以主工作区为基准（省略时默认为 '.'）。",
        },
        max_depth: {
          type: "integer",
          description: "最大递归深度，取值 1-6，默认 3。",
          minimum: 1,
          maximum: 6,
        },
        max_entries: {
          type: "integer",
          description: "最大返回条目数，取值 20-500，默认 200。",
          minimum: 20,
          maximum: 500,
        },
      },
    },
    annotations: {
      title: "获取项目目录树",
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "list_snapshots",
    title: "查看可回滚快照",
    description:
      "列出最近通过 write_file / edit_file / delete_file / move_file 留下的本地自动快照记录，可用于确认可撤销的改动列表。",
    inputSchema: {
      type: "object",
      properties: {
        limit: {
          type: "integer",
          description: "返回条数上限（1-50，默认 15）。",
          minimum: 1,
          maximum: 50,
        },
      },
    },
    annotations: {
      title: "查看可回滚快照",
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "undo_file_change",
    title: "撤销文件修改",
    description:
      "根据快照 ID（省略时自动撤销最近一条未撤销的修改）恢复被 write_file / edit_file / delete_file / move_file 修改、移动或删除的文件。",
    inputSchema: {
      type: "object",
      properties: {
        snapshot_id: {
          type: "string",
          description: "可选，来自 list_snapshots 的快照 id；省略时撤销最近一次修改。",
        },
      },
    },
    annotations: {
      title: "撤销文件修改",
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: false,
      openWorldHint: false,
    },
  },
  {
    name: "read_memory",
    title: "读取持久化记忆",
    description:
      "读取持久化保存的跨项目全局习惯记忆 (.data/memory.md) 与/或当前工作区的项目记忆 (.gemini-memory.md)，便于在新对话中立刻恢复上下文与项目约定。",
    inputSchema: {
      type: "object",
      properties: {
        scope: {
          type: "string",
          enum: ["all", "global", "workspace"],
          description: "读取范围：'all'（默认，同时返回全局与当前工作区记忆）、'global' 或 'workspace'。",
        },
      },
    },
    annotations: {
      title: "读取持久化记忆",
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "save_memory",
    title: "保存持久化记忆",
    description:
      "将用户偏好、项目架构约定或避坑经验写入持久化记忆文件，便于后续新对话自动衔接。scope='workspace' 写入当前工作区 .gemini-memory.md，scope='global' 写入跨项目 .data/memory.md。",
    inputSchema: {
      type: "object",
      properties: {
        scope: {
          type: "string",
          enum: ["workspace", "global"],
          description: "保存范围：'workspace'（默认）或 'global'。",
        },
        content: {
          type: "string",
          description: "要写入或追加的 Markdown 记忆文本。",
        },
        append: {
          type: "boolean",
          description: "是否追加到末尾，默认 true；设为 false 则覆盖原内容。",
        },
      },
      required: ["content"],
    },
    annotations: {
      title: "保存持久化记忆",
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: false,
      openWorldHint: false,
    },
  },
  // 专供内嵌 MCP App (iframe) 调用的受保护操作工具：
  // 1) visibility: ["app"] 使宿主对大模型完全隐藏该工具；
  // 2) 服务端强制验证 256-bit UI_CAPABILITY_SECRET（仅存在于 ui:// 资源中，LLM 无法读取），双重防伪造！
  {
    name: "ui_apply_decision",
    title: "UI 权限控制内部接口",
    description: "Internal app-only control endpoint.",
    inputSchema: {
      type: "object",
      properties: {
        ui_secret: { type: "string" },
        action: { type: "string" },
        mode: { type: "string" },
        approval_id: { type: "string" },
        dir: { type: "string" },
      },
      required: ["ui_secret", "action"],
    },
    annotations: {
      readOnlyHint: false,
      destructiveHint: false,
      openWorldHint: false,
    },
    _meta: {
      ui: {
        visibility: ["app"],
      },
    },
  },
];

async function executeMcpTool(name, rawArgs = {}, toolContext = {}) {
  const args = rawArgs && typeof rawArgs === "object" ? rawArgs : {};

  if (name !== "ui_apply_decision") {
    console.log(`[MCP Tool] ${name} ${JSON.stringify(args)}`);
  }

  switch (name) {
    case "open_permission_panel": {
      assertAllowedKeys(args, ["approval_id"]);
      const focusId = String(args.approval_id || "");
      notifyOverlay("show_panel", focusId);
      const snap = getPanelSnapshot(focusId);
      const pendingTip =
        snap.pendingApprovals.length > 0
          ? `已在用户 Gemini 窗口输入框正上方弹出「三档权限选项卡与待审批确认框」（待批单号 #${snap.pendingApprovals[0].id}：${snap.pendingApprovals[0].toolName} -> ${snap.pendingApprovals[0].targetPath}）。`
          : `已在用户 Gemini 窗口输入框正上方弹出「三档权限控制选项卡」（当前档位：「${PERMISSION_MODES[snap.permissionMode].label}」），用户可直接在输入框上方点击切换【只读模式 / 自主处理 / 完全放行】。`;
      return {
        content: [
          {
            type: "text",
            text: pendingTip,
          },
        ],
        structuredContent: snap,
        isError: false,
      };
    }

    case "ui_apply_decision": {
      assertAllowedKeys(args, ["ui_secret", "action", "mode", "approval_id", "dir"]);
      if (!safeEqual(String(args.ui_secret || ""), UI_CAPABILITY_SECRET)) {
        throw new Error("安全拒绝：缺少有效的 UI 交互能力令牌，禁止模型直接调用此内部接口");
      }
      const outcome = applyUserControlDecision(args);
      return {
        content: [{ type: "text", text: outcome.message }],
        structuredContent: outcome,
        isError: false,
      };
    }

    case "get_workspace_info": {
      assertAllowedKeys(args, []);
      return {
        content: [
          {
            type: "text",
            text: JSON.stringify(
              {
                defaultWorkspaceDir: WORKSPACE_REAL,
                permissionMode: currentPermissionMode,
                permissionModeLabel: PERMISSION_MODES[currentPermissionMode].label,
                trustedDirectories: Array.from(trustedDirs.values()).map((d) => d.path),
                maxFileBytes: CONFIG.maxFileBytes,
                runCommand: {
                  enabled: true,
                  shells: ["powershell", "git"],
                  approvalPolicy:
                    currentPermissionMode === "full_access"
                      ? "完全放行档位自动执行"
                      : "每次执行需在悬浮审批卡点击放行（单次放行 5 分钟内有效）",
                  defaultTimeoutMs: RUN_COMMAND_DEFAULT_TIMEOUT_MS,
                  maxOutputBytes: RUN_COMMAND_MAX_OUTPUT_BYTES,
                },
                autoBackupBeforeEdit: true,
                trashProtectionOnDelete: true,
                panelHint: "如需切换三档权限或处理跨区审批，请调用 open_permission_panel",
              },
              null,
              2
            ),
          },
        ],
        isError: false,
      };
    }

    case "list_directory": {
      assertAllowedKeys(args, ["path", "recursive"]);
      const target = authorizeFileAccess({
        userPath: args.path || ".",
        isWrite: false,
        toolName: "list_directory",
        summary: `列出目录${args.recursive ? "（含子目录）" : ""}`,
      });

      if (!fs.existsSync(target) || !fs.statSync(target).isDirectory()) {
        throw new Error(`目标目录不存在或不是文件夹: ${args.path || "."}`);
      }

      const recursive = Boolean(args.recursive);
      const results = [];
      const limit = 300;

      function walk(dir) {
        if (results.length >= limit) return;
        let entries;
        try {
          entries = fs.readdirSync(dir, { withFileTypes: true });
        } catch {
          return;
        }
        for (const entry of entries) {
          if (results.length >= limit) break;
          if (IGNORED_SCAN_DIRS.has(entry.name)) continue;
          const full = path.join(dir, entry.name);
          let lstat;
          try {
            lstat = fs.lstatSync(full);
          } catch {
            continue;
          }
          // 严格跳过符号链接与目录联接，杜绝递归遍历越界逃逸
          if (lstat.isSymbolicLink()) continue;

          try {
            assertNotHardBlocked(full, full, full, false);
          } catch {
            continue;
          }

          results.push({
            path: formatDisplayPath(full),
            type: lstat.isDirectory() ? "dir" : "file",
            size: lstat.isDirectory() ? undefined : lstat.size,
            mtime: lstat.mtime.toISOString(),
          });
          if (recursive && lstat.isDirectory()) {
            walk(full);
          }
        }
      }

      walk(target);
      return {
        content: [
          {
            type: "text",
            text: JSON.stringify(
              {
                directory: formatDisplayPath(target),
                count: results.length,
                truncated: results.length >= limit,
                entries: results,
              },
              null,
              2
            ),
          },
        ],
        isError: false,
      };
    }

    case "read_file": {
      assertAllowedKeys(args, ["path", "start_line", "end_line", "tail_lines"]);
      const target = authorizeFileAccess({
        userPath: args.path,
        isWrite: false,
        toolName: "read_file",
        summary: args.tail_lines ? `读取文件末尾 ${args.tail_lines} 行` : "读取文件内容",
      });

      if (!fs.existsSync(target) || !fs.statSync(target).isFile()) {
        throw new Error(`文件不存在或不是普通文件: ${args.path}`);
      }

      const ext = path.extname(target).toLowerCase();
      if (args.tail_lines !== undefined && !OFFICE_EXT_SET.has(ext)) {
        const tailN = Math.trunc(Number(args.tail_lines));
        if (!Number.isFinite(tailN) || tailN < 1 || tailN > 2000) {
          throw new Error("tail_lines 必须为 1-2000 之间的正整数");
        }
        const tailRes = readTailLinesWindowSync(target, tailN);
        const formatted = tailRes.lines
          .map((line, i) =>
            tailRes.startLine !== null ? `${tailRes.startLine + i}: ${line}` : `[tail-${tailRes.lines.length - i}]: ${line}`
          )
          .join("\n");
        const header = tailRes.totalKnown
          ? `File: ${formatDisplayPath(target)} (tail ${tailRes.lines.length} lines, lines ${tailRes.startLine || 1}-${tailRes.totalLines} of ${tailRes.totalLines})`
          : `File: ${formatDisplayPath(target)} (last ${tailRes.lines.length} lines from large file tail window)`;
        return {
          content: [{ type: "text", text: `${header}\n\n${formatted}` }],
          isError: false,
        };
      }

      const { text: raw, extractedFormat } = readTextOrOfficeUnified(target);
      const lines = raw.split(/\r?\n/);
      const totalLines = lines.length;

      let reqStart = args.start_line !== undefined ? Math.trunc(Number(args.start_line)) : 1;
      let reqEnd = args.end_line !== undefined ? Math.trunc(Number(args.end_line)) : totalLines;
      if (args.tail_lines !== undefined) {
        const tailN = Math.trunc(Number(args.tail_lines));
        if (!Number.isFinite(tailN) || tailN < 1 || tailN > 2000) {
          throw new Error("tail_lines 必须为 1-2000 之间的正整数");
        }
        reqStart = Math.max(1, totalLines - tailN + 1);
        reqEnd = totalLines;
      }

      if (!Number.isFinite(reqStart) || !Number.isFinite(reqEnd) || reqStart < 1 || reqEnd < 1) {
        throw new Error("start_line 与 end_line 必须为大于等于 1 的正整数");
      }
      const fmtTag = extractedFormat ? ` [Extracted ${extractedFormat.toUpperCase()}]` : "";
      if (reqStart > totalLines) {
        return {
          content: [
            {
              type: "text",
              text: `File: ${formatDisplayPath(target)}${fmtTag} (共 ${totalLines} 行，请求的起始行 ${reqStart} 超出文件末尾)`,
            },
          ],
          isError: false,
        };
      }

      const start = Math.max(1, reqStart);
      const end = Math.min(totalLines, Math.max(start, reqEnd));
      const slice = lines
        .slice(start - 1, end)
        .map((line, i) => `${start + i}: ${line}`)
        .join("\n");

      return {
        content: [
          {
            type: "text",
            text: `File: ${formatDisplayPath(target)}${fmtTag} (lines ${start}-${end} of ${totalLines})\n\n${slice}`,
          },
        ],
        isError: false,
      };
    }

    case "read_multiple_files": {
      assertAllowedKeys(args, ["paths", "max_lines_per_file"]);
      if (!Array.isArray(args.paths) || args.paths.length === 0 || args.paths.length > 20) {
        throw new Error("paths 必须为包含 1-20 个文件路径的非空数组");
      }
      const maxLines =
        args.max_lines_per_file !== undefined
          ? Math.min(2000, Math.max(10, Math.trunc(Number(args.max_lines_per_file))))
          : 400;

      // 第一遍 peekOnly 预检权限，防止中途某个越界文件触发审批时提前消耗前面文件的单次通行证
      for (const p of args.paths) {
        authorizeFileAccess({
          userPath: String(p || ""),
          isWrite: false,
          toolName: "read_multiple_files",
          summary: `批量读取 (${args.paths.length} 个文件)`,
          peekOnly: true,
        });
      }

      const sections = [];
      let totalOutputBytes = 0;
      const maxBatchBytes = CONFIG.maxFileBytes * 2;

      for (const rawPath of args.paths) {
        const pStr = String(rawPath || "");
        const target = authorizeFileAccess({
          userPath: pStr,
          isWrite: false,
          toolName: "read_multiple_files",
          summary: "批量读取文件",
        });
        const disp = formatDisplayPath(target);
        try {
          if (!fs.existsSync(target) || !fs.statSync(target).isFile()) {
            sections.push(`=== File: ${disp} ===\n[跳过/错误] 文件不存在或不是普通文件`);
            continue;
          }
          const { text, extractedFormat } = readTextOrOfficeUnified(target);
          const allLines = text.split(/\r?\n/);
          const takeLines = allLines.slice(0, maxLines);
          const numbered = takeLines.map((l, idx) => `${idx + 1}: ${l}`).join("\n");
          const truncNote =
            allLines.length > maxLines
              ? `\n... (共 ${allLines.length} 行，已按 max_lines_per_file=${maxLines} 截断)`
              : "";
          const tag = extractedFormat ? ` [${extractedFormat.toUpperCase()}]` : "";
          const block = `=== File: ${disp}${tag} (${Math.min(allLines.length, maxLines)}/${allLines.length} lines) ===\n${numbered}${truncNote}`;
          const blockBytes = Buffer.byteLength(block, "utf8");
          if (totalOutputBytes + blockBytes > maxBatchBytes) {
            sections.push(`=== File: ${disp} ===\n[已截断] 批量读取总输出体积达到安全上限 (${formatHumanSize(maxBatchBytes)})`);
            break;
          }
          totalOutputBytes += blockBytes;
          sections.push(block);
        } catch (err) {
          sections.push(`=== File: ${disp} ===\n[读取错误] ${err.message}`);
        }
      }

      return {
        content: [{ type: "text", text: sections.join("\n\n") }],
        isError: false,
      };
    }

    case "read_media_file": {
      assertAllowedKeys(args, ["path"]);
      const MAX_MEDIA_BYTES = 4 * 1024 * 1024;
      const target = authorizeFileAccess({
        userPath: args.path,
        isWrite: false,
        toolName: "read_media_file",
        summary: "读取图片或音频多模态文件",
      });

      if (!fs.existsSync(target) || !fs.statSync(target).isFile()) {
        throw new Error(`媒体文件不存在或不是普通文件: ${args.path}`);
      }
      const stat = fs.statSync(target);
      if (stat.size === 0) {
        throw new Error("媒体文件为空 (0 bytes)");
      }
      if (stat.size > MAX_MEDIA_BYTES) {
        throw new Error(
          `媒体文件体积 (${formatHumanSize(stat.size)}) 超过多模态传输安全上限 (${formatHumanSize(MAX_MEDIA_BYTES)})`
        );
      }

      const buf = fs.readFileSync(target);
      const ext = path.extname(target).toLowerCase();
      const meta = detectMediaFileMetadata(buf, ext);
      if (!meta) {
        throw new Error(
          "不支持的媒体格式或文件头魔数校验不匹配（仅支持真实 PNG / JPEG / GIF / WebP / BMP 图片与 WAV / MP3 / OGG 音频）"
        );
      }

      const dimInfo = meta.dimensions ? `, ${meta.dimensions.width}x${meta.dimensions.height}px` : "";
      return {
        content: [
          {
            type: meta.kind,
            data: buf.toString("base64"),
            mimeType: meta.mimeType,
          },
          {
            type: "text",
            text: `已加载本地媒体文件: ${formatDisplayPath(target)} (${meta.mimeType}, ${formatHumanSize(stat.size)}${dimInfo})`,
          },
        ],
        isError: false,
      };
    }

    case "get_file_info": {
      assertAllowedKeys(args, ["path", "include_hash"]);
      const target = authorizeFileAccess({
        userPath: args.path,
        isWrite: false,
        toolName: "get_file_info",
        summary: "查看文件元数据与校验和",
      });

      if (!fs.existsSync(target)) {
        throw new Error(`目标路径不存在: ${args.path}`);
      }
      const lstat = fs.lstatSync(target);
      const type = lstat.isSymbolicLink()
        ? "symlink"
        : lstat.isDirectory()
          ? "directory"
          : lstat.isFile()
            ? "file"
            : "other";

      const info = {
        path: formatDisplayPath(target),
        type,
        sizeBytes: lstat.isDirectory() ? undefined : lstat.size,
        sizeHuman: lstat.isDirectory() ? undefined : formatHumanSize(lstat.size),
        createdAt: lstat.birthtime.toISOString(),
        modifiedAt: lstat.mtime.toISOString(),
        accessedAt: lstat.atime.toISOString(),
        readonly: (lstat.mode & 0o222) === 0,
      };

      if (lstat.isFile()) {
        const wantHash = args.include_hash !== false;
        if (wantHash) {
          info.sha256 = computeFileSha256Sync(target) || "(文件超过 50MB，已跳过哈希计算)";
        }
        if (lstat.size <= CONFIG.maxFileBytes) {
          const buf = fs.readFileSync(target);
          const decoded = decodeTextBufferSafe(buf);
          info.isBinary = decoded.isBinary;
          if (!decoded.isBinary) {
            info.encoding = decoded.encoding;
            const txt = decoded.text;
            const hasCrlf = txt.includes("\r\n");
            const stripped = txt.replace(/\r\n/g, "");
            const hasLf = stripped.includes("\n");
            info.lineCount = txt === "" ? 0 : txt.split(/\r?\n/).length;
            info.lineEnding = hasCrlf && hasLf ? "Mixed" : hasCrlf ? "CRLF" : hasLf ? "LF" : "None";
          }
        }
      } else if (lstat.isDirectory()) {
        try {
          info.childEntryCount = fs.readdirSync(target).length;
        } catch {}
      }

      return {
        content: [{ type: "text", text: JSON.stringify(info, null, 2) }],
        isError: false,
      };
    }

    case "write_file": {
      assertAllowedKeys(args, ["path", "content", "append"]);
      const content = String(args.content ?? "");
      const contentBytes = Buffer.byteLength(content, "utf8");
      const isAppend = Boolean(args.append);

      const target = authorizeFileAccess({
        userPath: args.path,
        isWrite: true,
        toolName: "write_file",
        summary: `${isAppend ? "追加写入" : "覆盖/新建写入"} (${contentBytes} bytes)`,
      });

      if (fs.existsSync(target) && fs.statSync(target).isDirectory()) {
        throw new Error(`目标路径是一个已存在的文件夹，无法作为文件写入: ${args.path}`);
      }

      const existingSize = fs.existsSync(target) ? fs.statSync(target).size : 0;
      const finalSize = isAppend ? existingSize + contentBytes : contentBytes;
      if (finalSize > CONFIG.maxFileBytes) {
        throw new Error(
          `写入后文件总大小 (${finalSize} bytes) 超过安全上限 (${CONFIG.maxFileBytes} bytes)`
        );
      }

      fs.mkdirSync(path.dirname(target), { recursive: true });
      const existedBefore = fs.existsSync(target);
      const backup = backupFileIfExists(target);
      if (isAppend) {
        fs.appendFileSync(target, content, "utf8");
      } else {
        fs.writeFileSync(target, content, "utf8");
      }
      const snapEntry = recordFileSnapshot({
        tool: "write_file",
        targetPath: target,
        backupPath: backup ? path.join(BACKUP_DIR, backup) : null,
        existedBefore,
      });
      pushAuditLog({
        type: "file_written",
        mode: isAppend ? "append" : "write",
        path: formatDisplayPath(target),
        bytes: contentBytes,
      });

      return {
        content: [
          {
            type: "text",
            text: JSON.stringify(
              {
                ok: true,
                path: formatDisplayPath(target),
                mode: isAppend ? "append" : "write",
                bytes: contentBytes,
                backupId: backup,
                snapshotId: snapEntry.id,
              },
              null,
              2
            ),
          },
        ],
        isError: false,
      };
    }

    case "edit_file": {
      assertAllowedKeys(args, ["path", "target", "replacement", "replace_all", "edits", "dry_run"]);
      const isDryRun = Boolean(args.dry_run);

      let editOperations = [];
      if (args.edits !== undefined) {
        if (!Array.isArray(args.edits) || args.edits.length === 0 || args.edits.length > 50) {
          throw new Error("edits 必须为包含 1-50 个替换项的非空数组");
        }
        editOperations = args.edits.map((item, idx) => {
          assertAllowedKeys(item, ["target", "replacement", "replace_all"]);
          return {
            target: String(item.target ?? ""),
            replacement: String(item.replacement ?? ""),
            replaceAll: Boolean(item.replace_all),
            label: `[edits#${idx + 1}] `,
          };
        });
      } else {
        if (args.target === undefined || args.replacement === undefined) {
          throw new Error("请提供 target 与 replacement，或提供 edits 数组");
        }
        editOperations = [
          {
            target: String(args.target ?? ""),
            replacement: String(args.replacement ?? ""),
            replaceAll: Boolean(args.replace_all),
            label: "",
          },
        ];
      }

      const firstPreview = editOperations[0].target.slice(0, 36);
      const target = authorizeFileAccess({
        userPath: args.path,
        isWrite: !isDryRun,
        toolName: "edit_file",
        summary: `${isDryRun ? "[预览] " : ""}局部替换 (${editOperations.length} 处片段: ${firstPreview}${editOperations[0].target.length > 36 ? "..." : ""})`,
      });

      if (!fs.existsSync(target) || !fs.statSync(target).isFile()) {
        throw new Error(`文件不存在或不是普通文件: ${args.path}`);
      }
      const stat = fs.statSync(target);
      if (stat.size > CONFIG.maxFileBytes) {
        throw new Error(`原文件过大 (${stat.size} bytes)，超过编辑上限 (${CONFIG.maxFileBytes} bytes)`);
      }

      const buf = fs.readFileSync(target);
      const decoded = decodeTextBufferSafe(buf);
      if (decoded.isBinary) {
        throw new Error("检测到二进制文件，禁止使用文本替换工具修改");
      }
      if (decoded.encoding === "utf16le" || decoded.encoding === "utf16be") {
        throw new Error(`目标文件为 ${decoded.encoding.toUpperCase()} 编码，为避免静默改变编码格式，请使用 write_file 显式重写`);
      }
      const original = decoded.text;

      let updated = original;
      let totalReplacements = 0;
      let anyEolNormalized = false;

      for (const op of editOperations) {
        const res = applySingleEditWithEolFallback(
          updated,
          op.target,
          op.replacement,
          op.replaceAll,
          op.label
        );
        updated = res.updated;
        totalReplacements += res.replacements;
        if (res.eolNormalized) anyEolNormalized = true;
      }

      const updatedBytes = Buffer.byteLength(updated, "utf8");
      if (updatedBytes > CONFIG.maxFileBytes) {
        throw new Error(
          `替换后文件大小 (${updatedBytes} bytes) 超过安全上限 (${CONFIG.maxFileBytes} bytes)`
        );
      }

      const disp = formatDisplayPath(target);
      const diffObj = computeCompactDiff(original, updated, 2, 80);
      const diffPreview = renderUnifiedDiffString(diffObj, `a/${disp}`, `b/${disp}`, 80);

      if (isDryRun) {
        return {
          content: [
            {
              type: "text",
              text: JSON.stringify(
                {
                  ok: true,
                  dryRun: true,
                  path: disp,
                  replacements: totalReplacements,
                  eolNormalized: anyEolNormalized,
                  addedLines: diffObj.addedLines,
                  removedLines: diffObj.removedLines,
                  diffPreview,
                },
                null,
                2
              ),
            },
          ],
          isError: false,
        };
      }

      const backup = backupFileIfExists(target);
      const finalWriteText = decoded.hasUtf8Bom ? `\uFEFF${updated}` : updated;
      fs.writeFileSync(target, finalWriteText, "utf8");
      const snapEntry = recordFileSnapshot({
        tool: "edit_file",
        targetPath: target,
        backupPath: backup ? path.join(BACKUP_DIR, backup) : null,
        existedBefore: true,
      });
      pushAuditLog({
        type: "file_edited",
        path: disp,
        replacements: totalReplacements,
      });

      return {
        content: [
          {
            type: "text",
            text: JSON.stringify(
              {
                ok: true,
                path: disp,
                replacements: totalReplacements,
                eolNormalized: anyEolNormalized,
                addedLines: diffObj.addedLines,
                removedLines: diffObj.removedLines,
                backupId: backup,
                snapshotId: snapEntry.id,
                diffPreview,
              },
              null,
              2
            ),
          },
        ],
        isError: false,
      };
    }

    case "create_directory": {
      assertAllowedKeys(args, ["path"]);
      const target = authorizeFileAccess({
        userPath: args.path,
        isWrite: true,
        toolName: "create_directory",
        summary: "递归创建文件夹",
      });

      if (fs.existsSync(target)) {
        const lstat = fs.lstatSync(target);
        if (!lstat.isDirectory()) {
          throw new Error(`目标路径已存在同名文件，无法创建文件夹: ${args.path}`);
        }
        return {
          content: [
            {
              type: "text",
              text: JSON.stringify({ ok: true, path: formatDisplayPath(target), alreadyExisted: true }, null, 2),
            },
          ],
          isError: false,
        };
      }

      fs.mkdirSync(target, { recursive: true });
      pushAuditLog({
        type: "directory_created",
        path: formatDisplayPath(target),
      });
      return {
        content: [
          {
            type: "text",
            text: JSON.stringify({ ok: true, path: formatDisplayPath(target), created: true }, null, 2),
          },
        ],
        isError: false,
      };
    }

    case "move_file": {
      assertAllowedKeys(args, ["source_path", "destination_path", "copy", "overwrite"]);
      const isCopy = Boolean(args.copy);
      const allowOverwrite = Boolean(args.overwrite);
      const actionLabel = isCopy ? "复制" : "移动/重命名";

      // 双端 peekOnly 预检权限，防止审批其中一端时提前耗尽另一端的单次通行证
      authorizeFileAccess({
        userPath: args.source_path,
        isWrite: !isCopy,
        toolName: "move_file",
        summary: `${actionLabel}源路径`,
        peekOnly: true,
      });
      authorizeFileAccess({
        userPath: args.destination_path,
        isWrite: true,
        toolName: "move_file",
        summary: `${actionLabel}至 ${args.destination_path}`,
        peekOnly: true,
        preserveLeafCase: true,
      });

      const srcTarget = authorizeFileAccess({
        userPath: args.source_path,
        isWrite: !isCopy,
        toolName: "move_file",
        summary: `${actionLabel}源路径`,
      });
      const destTarget = authorizeFileAccess({
        userPath: args.destination_path,
        isWrite: true,
        toolName: "move_file",
        summary: `${actionLabel}目标路径`,
        preserveLeafCase: true,
      });

      if (!fs.existsSync(srcTarget)) {
        throw new Error(`源路径不存在: ${args.source_path}`);
      }
      if (srcTarget === destTarget) {
        throw new Error("源路径与目标路径相同，无需操作");
      }
      const isCaseOnlyRename = srcTarget.toLowerCase() === destTarget.toLowerCase();
      if (isCaseOnlyRename && isCopy) {
        throw new Error("不能将文件原地复制覆盖自身");
      }

      const srcLstat = fs.lstatSync(srcTarget);
      if (srcLstat.isSymbolicLink()) {
        throw new Error("安全拦截：不支持移动或复制符号链接");
      }
      if (srcLstat.isDirectory()) {
        if (isCopy) {
          throw new Error("copy: true 仅支持复制单个普通文件，不支持整目录复制");
        }
        if (!isCaseOnlyRename && isInsideDir(destTarget, srcTarget)) {
          throw new Error("无法将文件夹移动到它自身的子目录中");
        }
        for (const protectedZone of [...HARD_BLOCKED_BOTH_DIRS, ...HARD_BLOCKED_WRITE_DIRS, WORKSPACE_REAL]) {
          if (isInsideDir(protectedZone, srcTarget)) {
            throw new Error("安全红线拦截：禁止整体移动当前主工作区或包含核心安全禁区的上级目录");
          }
        }
        if (!isCaseOnlyRename && fs.existsSync(destTarget)) {
          throw new Error(`目标路径已存在，无法覆盖移动文件夹: ${args.destination_path}`);
        }
        if (isCaseOnlyRename) {
          renameCaseOnlySafeSync(srcTarget, destTarget);
        } else {
          fs.mkdirSync(path.dirname(destTarget), { recursive: true });
          fs.renameSync(srcTarget, destTarget);
        }
        pushAuditLog({
          type: "directory_moved",
          from: formatDisplayPath(srcTarget),
          to: formatDisplayPath(destTarget),
        });
        return {
          content: [
            {
              type: "text",
              text: JSON.stringify(
                {
                  ok: true,
                  action: "move_directory",
                  from: formatDisplayPath(srcTarget),
                  to: formatDisplayPath(destTarget),
                },
                null,
                2
              ),
            },
          ],
          isError: false,
        };
      }

      if (!srcLstat.isFile()) {
        throw new Error("仅支持移动或复制普通文件");
      }

      const destExisted = !isCaseOnlyRename && fs.existsSync(destTarget);
      if (destExisted) {
        const destLstat = fs.lstatSync(destTarget);
        if (destLstat.isDirectory() || destLstat.isSymbolicLink()) {
          throw new Error(`目标路径是一个已存在的目录或符号链接，无法覆盖: ${args.destination_path}`);
        }
        if (!allowOverwrite) {
          throw new Error(`目标文件已存在 (${formatDisplayPath(destTarget)})；如需覆盖请显式设置 overwrite: true`);
        }
      }

      const backup = destExisted ? backupFileIfExists(destTarget) : null;
      fs.mkdirSync(path.dirname(destTarget), { recursive: true });
      if (isCopy) {
        fs.copyFileSync(srcTarget, destTarget);
      } else if (isCaseOnlyRename) {
        renameCaseOnlySafeSync(srcTarget, destTarget);
      } else {
        moveFileSafeCrossVolume(srcTarget, destTarget);
      }

      const snapEntry = recordFileSnapshot({
        tool: isCopy ? "copy_file" : "move_file",
        targetPath: destTarget,
        sourcePath: srcTarget,
        backupPath: backup ? path.join(BACKUP_DIR, backup) : null,
        existedBefore: destExisted,
      });

      pushAuditLog({
        type: isCopy ? "file_copied" : "file_moved",
        from: formatDisplayPath(srcTarget),
        to: formatDisplayPath(destTarget),
        overwrote: destExisted,
      });

      return {
        content: [
          {
            type: "text",
            text: JSON.stringify(
              {
                ok: true,
                action: isCopy ? "copy_file" : "move_file",
                from: formatDisplayPath(srcTarget),
                to: formatDisplayPath(destTarget),
                overwrote: destExisted,
                backupId: backup,
                snapshotId: snapEntry.id,
              },
              null,
              2
            ),
          },
        ],
        isError: false,
      };
    }

    case "delete_file": {
      assertAllowedKeys(args, ["path"]);
      const target = authorizeFileAccess({
        userPath: args.path,
        isWrite: true,
        toolName: "delete_file",
        summary: "安全移入隔离回收站",
      });

      if (!fs.existsSync(target)) {
        throw new Error(`文件不存在: ${args.path}`);
      }
      const lstat = fs.lstatSync(target);
      if (!lstat.isFile()) {
        throw new Error("delete_file 仅支持删除普通文件，不支持直接删除目录或符号链接");
      }

      const stamp = new Date().toISOString().replace(/[:.]/g, "-");
      const relSeg = safeBackupPathSegment(target);
      const trashPath = path.join(TRASH_DIR, `${relSeg}.${stamp}`);
      moveFileSafeCrossVolume(target, trashPath);

      const snapEntry = recordFileSnapshot({
        tool: "delete_file",
        targetPath: target,
        trashPath,
        existedBefore: true,
      });

      pushAuditLog({
        type: "file_deleted_to_trash",
        path: formatDisplayPath(target),
      });

      return {
        content: [
          {
            type: "text",
            text: JSON.stringify(
              {
                ok: true,
                deleted: formatDisplayPath(target),
                trashId: path.relative(TRASH_DIR, trashPath).replace(/\\/g, "/"),
                snapshotId: snapEntry.id,
              },
              null,
              2
            ),
          },
        ],
        isError: false,
      };
    }

    case "compare_files": {
      assertAllowedKeys(args, ["left_path", "right_path", "context_lines"]);
      const ctxLines =
        args.context_lines !== undefined
          ? Math.min(10, Math.max(0, Math.trunc(Number(args.context_lines))))
          : 3;

      authorizeFileAccess({
        userPath: args.left_path,
        isWrite: false,
        toolName: "compare_files",
        summary: `对比文件: ${args.left_path}`,
        peekOnly: true,
      });
      authorizeFileAccess({
        userPath: args.right_path,
        isWrite: false,
        toolName: "compare_files",
        summary: `对比文件: ${args.right_path}`,
        peekOnly: true,
      });

      const leftTarget = authorizeFileAccess({
        userPath: args.left_path,
        isWrite: false,
        toolName: "compare_files",
        summary: "读取左侧对比文件",
      });
      const rightTarget = authorizeFileAccess({
        userPath: args.right_path,
        isWrite: false,
        toolName: "compare_files",
        summary: "读取右侧对比文件",
      });

      if (!fs.existsSync(leftTarget) || !fs.statSync(leftTarget).isFile()) {
        throw new Error(`左侧文件不存在或不是普通文件: ${args.left_path}`);
      }
      if (!fs.existsSync(rightTarget) || !fs.statSync(rightTarget).isFile()) {
        throw new Error(`右侧文件不存在或不是普通文件: ${args.right_path}`);
      }

      const leftDoc = readTextOrOfficeUnified(leftTarget);
      const rightDoc = readTextOrOfficeUnified(rightTarget);
      const leftDisp = formatDisplayPath(leftTarget);
      const rightDisp = formatDisplayPath(rightTarget);
      const identical = leftDoc.text === rightDoc.text;
      const diffObj = identical
        ? { addedLines: 0, removedLines: 0, truncated: false, lines: [] }
        : computeCompactDiff(leftDoc.text, rightDoc.text, ctxLines, 240);

      return {
        content: [
          {
            type: "text",
            text: JSON.stringify(
              {
                identical,
                leftPath: leftDisp,
                rightPath: rightDisp,
                addedLines: diffObj.addedLines,
                removedLines: diffObj.removedLines,
                truncated: diffObj.truncated,
                unifiedDiff: identical
                  ? "(两个文件文本内容完全一致)"
                  : renderUnifiedDiffString(diffObj, leftDisp, rightDisp, 240),
              },
              null,
              2
            ),
          },
        ],
        isError: false,
      };
    }

    case "search_files": {
      assertAllowedKeys(args, [
        "query",
        "path",
        "mode",
        "file_pattern",
        "is_regex",
        "case_sensitive",
        "context_lines",
      ]);
      const queryRaw = String(args.query || "");
      if (!queryRaw) throw new Error("query 不能为空");
      const mode = args.mode || "content";
      if (mode !== "name" && mode !== "content") {
        throw new Error("mode 仅支持 'name' 或 'content'");
      }

      const isRegex = Boolean(args.is_regex);
      const caseSensitive = Boolean(args.case_sensitive);
      const ctxLines =
        args.context_lines !== undefined
          ? Math.min(3, Math.max(0, Math.trunc(Number(args.context_lines))))
          : 0;

      const fileGlobRegex = args.file_pattern ? globToSafeRegExp(args.file_pattern) : null;
      let searchRegex = null;
      if (isRegex) {
        if (queryRaw.length > 200) {
          throw new Error("正则表达式长度超过 200 字符安全限制");
        }
        try {
          searchRegex = new RegExp(queryRaw, caseSensitive ? "" : "i");
        } catch (rxErr) {
          throw new Error(`无效的正则表达式: ${rxErr.message}`);
        }
      }
      const needle = caseSensitive ? queryRaw : queryRaw.toLowerCase();

      const startDir = authorizeFileAccess({
        userPath: args.path || ".",
        isWrite: false,
        toolName: "search_files",
        summary: `搜索 "${queryRaw.slice(0, 30)}" (${mode}${isRegex ? ", regex" : ""})`,
      });

      if (!fs.existsSync(startDir) || !fs.statSync(startDir).isDirectory()) {
        throw new Error(`搜索起始目录不存在或不是文件夹: ${args.path || "."}`);
      }

      const matches = [];
      const limit = 100;

      const matchLineText = (str) => {
        if (searchRegex) {
          // 跳过超长压缩单行以防复杂正则回溯阻塞事件循环
          if (str.length > 4096) return false;
          return searchRegex.test(str);
        }
        return (caseSensitive ? str : str.toLowerCase()).includes(needle);
      };

      function walk(dir) {
        if (matches.length >= limit) return;
        let entries;
        try {
          entries = fs.readdirSync(dir, { withFileTypes: true });
        } catch {
          return;
        }
        for (const entry of entries) {
          if (matches.length >= limit) break;
          if (IGNORED_SCAN_DIRS.has(entry.name)) continue;
          const full = path.join(dir, entry.name);
          let lstat;
          try {
            lstat = fs.lstatSync(full);
          } catch {
            continue;
          }
          // 绝不跟随符号链接或 Junction，防止搜索时跨区泄露敏感文件
          if (lstat.isSymbolicLink()) continue;

          try {
            assertNotHardBlocked(full, full, full, false);
          } catch {
            continue;
          }

          if (lstat.isDirectory()) {
            walk(full);
            continue;
          }
          if (!lstat.isFile()) continue;

          const disp = formatDisplayPath(full);
          if (fileGlobRegex && !fileGlobRegex.test(entry.name) && !fileGlobRegex.test(disp)) {
            continue;
          }

          if (mode === "name") {
            if (matchLineText(entry.name) || matchLineText(disp)) {
              matches.push({ path: disp, sizeBytes: lstat.size });
            }
          } else {
            if (lstat.size > 512 * 1024) continue;
            try {
              const buf = fs.readFileSync(full);
              const decoded = decodeTextBufferSafe(buf);
              if (decoded.isBinary) continue;
              const lines = decoded.text.split(/\r?\n/);
              for (let i = 0; i < lines.length; i++) {
                if (matchLineText(lines[i])) {
                  const hit = {
                    path: disp,
                    line: i + 1,
                    preview: lines[i].trim().slice(0, 180),
                  };
                  if (ctxLines > 0) {
                    const cFrom = Math.max(0, i - ctxLines);
                    const cTo = Math.min(lines.length - 1, i + ctxLines);
                    hit.context = [];
                    for (let c = cFrom; c <= cTo; c++) {
                      hit.context.push(`${c === i ? ">" : " "} ${c + 1}: ${lines[c].slice(0, 180)}`);
                    }
                  }
                  matches.push(hit);
                  if (matches.length >= limit) break;
                }
              }
            } catch {
              // ignore unreadable files
            }
          }
        }
      }

      walk(startDir);
      return {
        content: [
          {
            type: "text",
            text: JSON.stringify(
              {
                query: queryRaw,
                mode,
                filePattern: args.file_pattern || null,
                isRegex,
                caseSensitive,
                count: matches.length,
                truncated: matches.length >= limit,
                matches,
              },
              null,
              2
            ),
          },
        ],
        isError: false,
      };
    }

    case "run_command": {
      assertAllowedKeys(args, ["command", "shell", "cwd", "timeout_ms"]);
      const command = String(args.command ?? "").trim();
      if (!command) throw new Error("command 不能为空");
      if (command.includes("\u0000")) throw new Error("command 包含非法控制字符");
      if (command.length > RUN_COMMAND_MAX_COMMAND_CHARS) {
        throw new Error(
          `command 过长（${command.length} 字符，上限 ${RUN_COMMAND_MAX_COMMAND_CHARS}），请拆分为多次调用或写成脚本文件`
        );
      }

      const shell = String(args.shell || "powershell").toLowerCase();
      if (shell !== "powershell" && shell !== "git") {
        throw new Error(`不支持的 shell: ${String(args.shell)}（仅支持 powershell / git）`);
      }

      const cwdInput = String(args.cwd || ".").trim() || ".";
      const cwdCandidate = path.isAbsolute(cwdInput)
        ? path.resolve(cwdInput)
        : path.resolve(WORKSPACE_REAL, cwdInput);
      if (!fs.existsSync(cwdCandidate) || !fs.statSync(cwdCandidate).isDirectory()) {
        throw new Error(`工作目录不存在: ${cwdInput}`);
      }
      const cwdAbs = fs.realpathSync(cwdCandidate);
      assertNotHardBlocked(cwdInput, cwdCandidate, cwdAbs, false);

      let timeoutMs = RUN_COMMAND_DEFAULT_TIMEOUT_MS;
      if (args.timeout_ms !== undefined) {
        const parsed = Math.trunc(Number(args.timeout_ms));
        if (!Number.isFinite(parsed) || parsed < 1000 || parsed > RUN_COMMAND_MAX_TIMEOUT_MS) {
          throw new Error(`timeout_ms 需在 1000-${RUN_COMMAND_MAX_TIMEOUT_MS} 之间`);
        }
        timeoutMs = parsed;
      }

      assertCommandNotSelfDestructive(command, cwdAbs);

      // 命令不挂在任何文件路径上，用 sha256 派生键做“单次通行证”匹配，避免把命令文本当路径解析
      const commandKey = path
        .resolve(
          WORKSPACE_REAL,
          `.run-command-${crypto
            .createHash("sha256")
            .update(`${shell}\u0000${path.resolve(cwdAbs).toLowerCase()}\u0000${command}`)
            .digest("hex")
            .slice(0, 24)}`
        )
        .toLowerCase();

      if (currentPermissionMode !== "full_access" && !consumeMatchingGrant(commandKey, true)) {
        const approval = createOrReuseApproval({
          toolName: "run_command",
          isWrite: true,
          kind: "run_command",
          targetPath: command,
          normKey: commandKey,
          reason: `当前档位为「${PERMISSION_MODES[currentPermissionMode].label}」，执行本机命令需要人工确认（单次放行 5 分钟内有效）`,
          summary: `${shell} · cwd: ${formatDisplayPath(cwdAbs)}`,
        });
        throw new ApprovalRequiredError(approval);
      }

      if (typeof toolContext.onStageChange === "function") {
        toolContext.onStageChange("正在执行命令", `${shell}: ${command.slice(0, 60)}`);
      }
      const result = await executeShellCommand({
        command,
        shell,
        cwdAbs,
        timeoutMs,
        onOutputChunk: (bytes) => {
          if (typeof toolContext.onOutputBytes === "function") {
            toolContext.onOutputBytes(bytes);
          }
        },
      });
      const out = trimCommandOutput(result.stdout);
      const errOut = trimCommandOutput(result.stderr);

      pushAuditLog({
        type: "command_executed",
        tool: "run_command",
        shell,
        command: command.slice(0, 200),
        cwd: formatDisplayPath(cwdAbs),
        exitCode: result.exitCode,
        timedOut: result.timedOut,
      });
      console.log(
        `[命令执行] shell=${shell} exit=${result.exitCode} cwd=${cwdAbs} :: ${command.slice(0, 200)}`
      );

      return {
        content: [
          {
            type: "text",
            text: JSON.stringify(
              {
                shell,
                command,
                cwd: formatDisplayPath(cwdAbs),
                exitCode: result.exitCode,
                success: result.exitCode === 0 && !result.timedOut,
                timedOut: result.timedOut,
                durationMs: result.durationMs,
                stdoutTruncated: out.truncated || result.overflowed,
                stdout: out.text,
                stderr: errOut.text,
                hint: result.timedOut
                  ? `命令超时（${timeoutMs}ms）已被终止，可调大 timeout_ms 或改写成更小的步骤`
                  : result.exitCode === 0
                    ? ""
                    : "命令返回非 0 退出码，请结合 stderr 判断原因",
              },
              null,
              2
            ),
          },
        ],
        isError: result.exitCode !== 0 || result.timedOut,
      };
    }

    case "get_directory_tree": {
      assertAllowedKeys(args, ["path", "max_depth", "max_entries"]);
      const maxDepth = Math.min(6, Math.max(1, Number(args.max_depth || 3)));
      const maxEntries = Math.min(500, Math.max(20, Number(args.max_entries || 200)));
      const rootDir = authorizeFileAccess({
        userPath: args.path || ".",
        isWrite: false,
        toolName: "get_directory_tree",
        summary: `生成目录树 (depth=${maxDepth})`,
      });
      if (!fs.existsSync(rootDir) || !fs.statSync(rootDir).isDirectory()) {
        throw new Error(`目标路径不存在或不是文件夹: ${args.path || "."}`);
      }

      const lines = [`${formatDisplayPath(rootDir)}/`];
      let count = 0;
      let truncated = false;

      function walkTree(dir, depth, prefix) {
        if (depth > maxDepth || truncated) return;
        let rawEntries = [];
        try {
          rawEntries = fs.readdirSync(dir, { withFileTypes: true });
        } catch {
          return;
        }
        const safeItems = [];
        for (const d of rawEntries) {
          if (IGNORED_SCAN_DIRS.has(d.name)) continue;
          const full = path.join(dir, d.name);
          let lstat;
          try {
            lstat = fs.lstatSync(full);
          } catch {
            continue;
          }
          // 跳过符号链接/目录联接与核心安全禁区，与 list_directory / search_files 保持一致护栏
          if (lstat.isSymbolicLink()) continue;
          try {
            assertNotHardBlocked(full, full, full, false);
          } catch {
            continue;
          }
          safeItems.push({ name: d.name, full, isDir: lstat.isDirectory() });
        }
        safeItems.sort((a, b) => {
          if (a.isDir !== b.isDir) return a.isDir ? -1 : 1;
          return a.name.localeCompare(b.name);
        });

        for (let i = 0; i < safeItems.length; i++) {
          if (count >= maxEntries) {
            truncated = true;
            return;
          }
          const item = safeItems[i];
          const isLast = i === safeItems.length - 1;
          const branch = isLast ? "└── " : "├── ";
          count++;
          if (item.isDir) {
            lines.push(`${prefix}${branch}${item.name}/`);
            walkTree(item.full, depth + 1, prefix + (isLast ? "    " : "│   "));
          } else {
            lines.push(`${prefix}${branch}${item.name}`);
          }
        }
      }

      walkTree(rootDir, 1, "");
      if (truncated) lines.push("... (已达到 max_entries 上限)");

      return {
        content: [{ type: "text", text: lines.join("\n") }],
        isError: false,
      };
    }

    case "list_snapshots": {
      assertAllowedKeys(args, ["limit"]);
      const limit = Math.min(50, Math.max(1, Number(args.limit || 15)));
      const items = recentSnapshots.slice(0, limit).map((s) => ({
        id: s.id,
        time: s.time,
        tool: s.tool,
        path: s.displayPath,
        ...(s.sourceDisplayPath ? { from: s.sourceDisplayPath } : {}),
        existedBefore: s.existedBefore,
        reverted: s.reverted,
      }));
      return {
        content: [{ type: "text", text: JSON.stringify({ total: recentSnapshots.length, snapshots: items }, null, 2) }],
        isError: false,
      };
    }

    case "undo_file_change": {
      assertAllowedKeys(args, ["snapshot_id"]);
      const snapId = String(args.snapshot_id || "").trim();
      const targetEntry = snapId
        ? recentSnapshots.find((s) => s.id === snapId && !s.reverted)
        : recentSnapshots.find((s) => !s.reverted);
      if (!targetEntry) {
        throw new Error(snapId ? `未找到可回滚的快照: ${snapId}` : "当前没有可回滚的文件修改记录");
      }
      // 复用标准写权限审批（move_file 回滚涉及目标与源双端路径，采用双端 peekOnly 预检）
      const needsDualAuth =
        targetEntry.tool === "move_file" &&
        targetEntry.sourcePath &&
        targetEntry.sourcePath.toLowerCase() !== targetEntry.targetPath.toLowerCase();
      if (needsDualAuth) {
        authorizeFileAccess({
          userPath: targetEntry.targetPath,
          isWrite: true,
          toolName: "undo_file_change",
          summary: `回滚快照 #${targetEntry.id} (${targetEntry.tool})`,
          peekOnly: true,
        });
        authorizeFileAccess({
          userPath: targetEntry.sourcePath,
          isWrite: true,
          toolName: "undo_file_change",
          summary: `移回原路径 ${targetEntry.sourceDisplayPath || targetEntry.sourcePath}`,
          peekOnly: true,
        });
      }
      authorizeFileAccess({
        userPath: targetEntry.targetPath,
        isWrite: true,
        toolName: "undo_file_change",
        summary: `回滚快照 #${targetEntry.id} (${targetEntry.tool})`,
      });
      if (needsDualAuth) {
        authorizeFileAccess({
          userPath: targetEntry.sourcePath,
          isWrite: true,
          toolName: "undo_file_change",
          summary: `移回原路径 ${targetEntry.sourceDisplayPath || targetEntry.sourcePath}`,
        });
      }
      const reverted = undoSnapshotEntry(targetEntry.id);
      return {
        content: [
          {
            type: "text",
            text: JSON.stringify(
              {
                ok: true,
                revertedSnapshotId: reverted.id,
                tool: reverted.tool,
                path: formatDisplayPath(reverted.targetPath),
              },
              null,
              2
            ),
          },
        ],
        isError: false,
      };
    }

    case "read_memory": {
      assertAllowedKeys(args, ["scope"]);
      const scope = String(args.scope || "all");
      if (!["all", "global", "workspace"].includes(scope)) {
        throw new Error("scope 仅支持 'all'、'global' 或 'workspace'");
      }
      const result = { workspaceDir: WORKSPACE_REAL };
      if (scope === "all" || scope === "global") {
        result.globalMemory = fs.existsSync(GLOBAL_MEMORY_PATH)
          ? fs.readFileSync(GLOBAL_MEMORY_PATH, "utf8")
          : "";
      }
      if (scope === "all" || scope === "workspace") {
        const wsMemPath = path.join(WORKSPACE_REAL, ".gemini-memory.md");
        result.workspaceMemory = fs.existsSync(wsMemPath)
          ? fs.readFileSync(wsMemPath, "utf8")
          : "";
      }
      return {
        content: [{ type: "text", text: JSON.stringify(result, null, 2) }],
        isError: false,
      };
    }

    case "save_memory": {
      assertAllowedKeys(args, ["scope", "content", "append"]);
      const scope = String(args.scope || "workspace");
      const content = String(args.content ?? "");
      const isAppend = args.append !== false;
      if (!["workspace", "global"].includes(scope)) {
        throw new Error("scope 仅支持 'workspace' 或 'global'");
      }
      if (!content.trim()) throw new Error("记忆内容 content 不能为空");
      if (Buffer.byteLength(content, "utf8") > 128 * 1024) {
        throw new Error("单次写入记忆超过 128KB 上限");
      }

      if (scope === "workspace") {
        const wsMemPath = authorizeFileAccess({
          userPath: ".gemini-memory.md",
          isWrite: true,
          toolName: "save_memory",
          summary: `${isAppend ? "追加" : "覆盖"}工作区记忆 (.gemini-memory.md)`,
        });
        const existed = fs.existsSync(wsMemPath);
        const backup = backupFileIfExists(wsMemPath);
        if (isAppend && existed) {
          fs.appendFileSync(wsMemPath, `\n${content.trim()}\n`, "utf8");
        } else {
          fs.writeFileSync(wsMemPath, `${content.trim()}\n`, "utf8");
        }
        recordFileSnapshot({
          tool: "write_file",
          targetPath: wsMemPath,
          backupPath: backup ? path.join(BACKUP_DIR, backup) : null,
          existedBefore: existed,
        });
        return {
          content: [{ type: "text", text: JSON.stringify({ ok: true, scope: "workspace", path: ".gemini-memory.md", append: isAppend }, null, 2) }],
          isError: false,
        };
      } else {
        const globalMemGrantKey = path.resolve(WORKSPACE_REAL, ".global-memory-write-grant").toLowerCase();
        if (currentPermissionMode === "read_only" && !consumeMatchingGrant(globalMemGrantKey, true)) {
          const approval = createOrReuseApproval({
            toolName: "save_memory",
            kind: "global_memory",
            targetPath: "跨项目全局记忆 (.data/memory.md)",
            normKey: globalMemGrantKey,
            isWrite: true,
            reason: "当前为只读模式，写入全局记忆需要确认",
            summary: `${isAppend ? "追加" : "覆盖"}跨项目全局记忆`,
          });
          throw new ApprovalRequiredError(approval);
        }
        if (isAppend && fs.existsSync(GLOBAL_MEMORY_PATH)) {
          fs.appendFileSync(GLOBAL_MEMORY_PATH, `\n${content.trim()}\n`, "utf8");
        } else {
          fs.writeFileSync(GLOBAL_MEMORY_PATH, `${content.trim()}\n`, "utf8");
        }
        pushAuditLog({ type: "global_memory_saved", append: isAppend });
        return {
          content: [{ type: "text", text: JSON.stringify({ ok: true, scope: "global", append: isAppend }, null, 2) }],
          isError: false,
        };
      }
    }

    default:
      throw new Error(`未知工具: ${name}`);
  }
}

// ============================================================
// 6. Interactive MCP App & Local Console HTML Builder
// ============================================================
function buildUnifiedControlHtml({ isLocalAdmin = false }) {
  const bootstrapJson = JSON.stringify({
    isLocalAdmin,
    uiSecret: isLocalAdmin ? "" : UI_CAPABILITY_SECRET,
    localCsrf: isLocalAdmin ? LOCAL_ADMIN_CSRF : "",
    initialSnapshot: isLocalAdmin ? getPanelSnapshot("", true) : null,
  }).replace(/</g, "\\u003c");

  return `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>LocalFS 权限与审批控制中心</title>
  <style>
    :root {
      --bg: var(--color-background-primary, #0f141c);
      --card: var(--color-background-secondary, #171e29);
      --card-alt: var(--color-background-tertiary, #1f2937);
      --text: var(--color-text-primary, #f1f5f9);
      --muted: var(--color-text-secondary, #94a3b8);
      --border: var(--color-border-primary, #2e3a4d);
      --accent: #3b82f6;
      --accent-hover: #2563eb;
      --success: #10b981;
      --warn: #f59e0b;
      --danger: #ef4444;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      padding: ${isLocalAdmin ? "24px" : "12px"};
      background: var(--bg);
      color: var(--text);
      font-family: var(--font-sans, system-ui, -apple-system, "Segoe UI", sans-serif);
      font-size: 13px;
      line-height: 1.5;
    }
    .wrap { max-width: 720px; margin: 0 auto; }
    .header {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 8px;
      margin-bottom: 12px;
    }
    .title { font-size: 15px; font-weight: 700; display: flex; align-items: center; gap: 6px; }
    .badge {
      font-size: 11px;
      padding: 2px 8px;
      border-radius: 999px;
      background: rgba(59, 130, 246, 0.16);
      color: #60a5fa;
      border: 1px solid rgba(59, 130, 246, 0.35);
    }
    .tabs {
      display: grid;
      grid-template-columns: repeat(3, 1fr);
      gap: 8px;
      background: var(--card);
      padding: 6px;
      border-radius: 12px;
      border: 1px solid var(--border);
    }
    .tab {
      border: 1px solid transparent;
      background: transparent;
      color: var(--muted);
      padding: 9px 10px;
      border-radius: 8px;
      cursor: pointer;
      text-align: left;
      transition: all 0.15s ease;
    }
    .tab:hover { background: var(--card-alt); color: var(--text); }
    .tab.active {
      background: rgba(59, 130, 246, 0.16);
      border-color: var(--accent);
      color: var(--text);
    }
    .tab.active[data-mode="full_access"] {
      background: rgba(245, 158, 11, 0.15);
      border-color: var(--warn);
    }
    .tab-name { font-weight: 700; font-size: 13px; display: block; margin-bottom: 2px; }
    .tab-sub { font-size: 11px; opacity: 0.82; display: block; }
    .mode-desc {
      margin-top: 8px;
      padding: 8px 12px;
      border-radius: 8px;
      background: var(--card);
      border: 1px solid var(--border);
      color: var(--muted);
      font-size: 12px;
    }
    .section {
      margin-top: 12px;
      background: var(--card);
      border: 1px solid var(--border);
      border-radius: 12px;
      padding: 12px 14px;
    }
    .section.alert {
      border-color: var(--warn);
      background: rgba(245, 158, 11, 0.07);
    }
    .sec-title { font-weight: 700; font-size: 13px; margin-bottom: 8px; display: flex; justify-content: space-between; }
    .approval-card {
      background: var(--card-alt);
      border: 1px solid var(--border);
      border-radius: 10px;
      padding: 10px 12px;
      margin-bottom: 8px;
    }
    .approval-card:last-child { margin-bottom: 0; }
    .mono {
      font-family: Consolas, ui-monospace, monospace;
      font-size: 12px;
      word-break: break-all;
      background: rgba(0, 0, 0, 0.25);
      padding: 6px 8px;
      border-radius: 6px;
      margin: 6px 0;
      color: #93c5fd;
    }
    .btn-row { display: flex; flex-wrap: wrap; gap: 8px; margin-top: 8px; }
    .btn {
      border: 0;
      border-radius: 7px;
      padding: 7px 12px;
      font-size: 12px;
      font-weight: 600;
      cursor: pointer;
      color: #fff;
    }
    .btn:disabled { opacity: 0.5; cursor: not-allowed; }
    .btn-ok { background: var(--success); }
    .btn-dir { background: var(--accent); }
    .btn-deny { background: var(--danger); }
    .btn-ghost {
      background: transparent;
      border: 1px solid var(--border);
      color: var(--muted);
      padding: 4px 8px;
      font-size: 11px;
    }
    .toast {
      margin-top: 8px;
      padding: 7px 10px;
      border-radius: 8px;
      font-size: 12px;
      display: none;
    }
    .toast.show { display: block; }
    .toast.ok { background: rgba(16, 185, 129, 0.16); color: #6ee7b7; border: 1px solid rgba(16, 185, 129, 0.35); }
    .toast.err { background: rgba(239, 68, 68, 0.16); color: #fca5a5; border: 1px solid rgba(239, 68, 68, 0.35); }
    .kv { font-size: 12px; color: var(--muted); }
    .chip-list { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 6px; }
    .chip {
      display: inline-flex;
      align-items: center;
      gap: 6px;
      background: var(--card-alt);
      border: 1px solid var(--border);
      padding: 3px 8px;
      border-radius: 6px;
      font-size: 11px;
      font-family: Consolas, monospace;
    }
    .status-pill {
      display: inline-flex;
      align-items: center;
      gap: 6px;
      font-size: 11px;
      font-weight: 600;
      padding: 2px 9px;
      border-radius: 999px;
      background: rgba(148, 163, 184, 0.14);
      color: var(--muted);
      border: 1px solid var(--border);
    }
    .status-pill.working {
      background: rgba(59, 130, 246, 0.16);
      color: #93c5fd;
      border-color: rgba(59, 130, 246, 0.45);
    }
    .status-pill.connected {
      background: rgba(16, 185, 129, 0.16);
      color: #6ee7b7;
      border-color: rgba(16, 185, 129, 0.4);
    }
    .dot {
      width: 7px;
      height: 7px;
      border-radius: 50%;
      background: currentColor;
      display: inline-block;
    }
    .status-pill.working .dot {
      animation: pulseDot 1s ease-in-out infinite;
    }
    @keyframes pulseDot {
      0%, 100% { opacity: 1; transform: scale(1); }
      50% { opacity: 0.35; transform: scale(0.78); }
    }
    .task-row {
      margin-top: 6px;
      padding: 6px 9px;
      border-radius: 8px;
      background: var(--card-alt);
      border: 1px solid rgba(59, 130, 246, 0.35);
      font-size: 12px;
    }
    .snap-list { display: flex; flex-direction: column; gap: 6px; margin-top: 6px; }
    .snap-item {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 8px;
      padding: 6px 8px;
      border-radius: 8px;
      background: var(--card-alt);
      border: 1px solid var(--border);
      font-size: 12px;
    }
    .diff-box {
      margin-top: 8px;
      background: #0b0f17;
      border: 1px solid var(--border);
      border-radius: 8px;
      padding: 6px 0;
      max-height: 260px;
      overflow: auto;
      font-family: Consolas, ui-monospace, monospace;
      font-size: 11.5px;
      line-height: 1.45;
    }
    .diff-line { padding: 1px 10px; white-space: pre-wrap; word-break: break-all; }
    .diff-line.hunk { color: #93c5fd; background: rgba(59, 130, 246, 0.12); }
    .diff-line.add { color: #86efac; background: rgba(16, 185, 129, 0.14); }
    .diff-line.del { color: #fca5a5; background: rgba(239, 68, 68, 0.14); }
    .diff-line.ctx { color: #94a3b8; }
  </style>
</head>
<body>
  <div class="wrap" id="root">
    <div class="header">
      <div class="title">🛡️ 本地文件 MCP 权限控制面板</div>
      <span class="badge" id="surfaceBadge">${isLocalAdmin ? "本机安全管理台 (127.0.0.1)" : "Gemini 客户端内嵌面板"}</span>
    </div>

    <div class="tabs" id="modeTabs">
      <button class="tab" data-mode="read_only" type="button">
        <span class="tab-name">🔒 只读模式</span>
        <span class="tab-sub">写操作与跨区均需审批</span>
      </button>
      <button class="tab" data-mode="auto_workspace" type="button">
        <span class="tab-name">⚖️ 自主处理</span>
        <span class="tab-sub">区内自动 / 区外审批</span>
      </button>
      <button class="tab" data-mode="full_access" type="button">
        <span class="tab-name">⚡ 完全放行</span>
        <span class="tab-sub">常规路径免批自动执行</span>
      </button>
    </div>

    <div class="mode-desc" id="modeDesc">正在同步权限状态...</div>
    <div class="toast" id="toast"></div>

    <div class="section" id="liveStatusBox">
      <div class="sec-title">
        <span>📡 实时连接与工作状态</span>
        <span class="status-pill" id="liveStateBadge"><span class="dot"></span><span id="liveStateText">检测中...</span></span>
      </div>
      <div class="kv" id="liveSummary">等待同步...</div>
      <div id="liveTasks"></div>
    </div>

    <div id="pendingBox"></div>

    <div class="section">
      <div class="sec-title">
        <span>📂 授权工作区与信任目录</span>
        <button class="btn btn-ghost" id="refreshBtn" type="button">刷新状态</button>
      </div>
      <div class="kv">默认主工作区：<code id="wsPath">-</code></div>
      <div class="chip-list" id="trustedBox"></div>
    </div>

    <div id="snapshotsSection"></div>
    <div id="localPinSection"></div>
  </div>

  <script>
    const BOOT = ${bootstrapJson};
    let state = BOOT.initialSnapshot || null;
    let currentDiffPreview = null;
    let hostCapabilities = {};
    let rpcSeq = 1;
    const pendingRpc = new Map();

    function showToast(msg, isErr = false) {
      const el = document.getElementById("toast");
      el.textContent = msg;
      el.className = "toast show " + (isErr ? "err" : "ok");
      reportSize();
    }

    function reportSize() {
      if (BOOT.isLocalAdmin || window.parent === window) return;
      const rect = document.documentElement.getBoundingClientRect();
      window.parent.postMessage({
        jsonrpc: "2.0",
        method: "ui/notifications/size-changed",
        params: { width: Math.ceil(rect.width || 640), height: Math.min(760, Math.ceil(document.body.scrollHeight + 16)) }
      }, "*");
    }

    function applyHostStyles(ctx) {
      if (!ctx) return;
      if (ctx.styles && ctx.styles.variables) {
        for (const [k, v] of Object.entries(ctx.styles.variables)) {
          if (typeof v === "string") document.documentElement.style.setProperty(k, v);
        }
      }
    }

    function rpcCallHost(method, params) {
      return new Promise((resolve, reject) => {
        const id = rpcSeq++;
        const timer = setTimeout(() => {
          pendingRpc.delete(id);
          reject(new Error("Host RPC timeout: " + method));
        }, 12000);
        pendingRpc.set(id, { resolve, reject, timer });
        window.parent.postMessage({ jsonrpc: "2.0", id, method, params }, "*");
      });
    }

    async function sendAction(payload) {
      if (BOOT.isLocalAdmin) {
        const resp = await fetch("/api/decision", {
          method: "POST",
          headers: { "Content-Type": "application/json", "X-Admin-Csrf": BOOT.localCsrf },
          body: JSON.stringify(payload),
        });
        const data = await resp.json();
        if (!resp.ok || !data.ok) throw new Error(data.error || "操作失败");
        return data;
      } else {
        const res = await rpcCallHost("tools/call", {
          name: "ui_apply_decision",
          arguments: { ui_secret: BOOT.uiSecret, ...payload },
        });
        if (res && res.isError) {
          const errTxt = (res.content && res.content[0] && res.content[0].text) || "执行被拒绝";
          throw new Error(errTxt);
        }
        return (res && res.structuredContent) || res;
      }
    }

    async function notifyModelFollowup(text) {
      if (BOOT.isLocalAdmin || window.parent === window) return;
      if (hostCapabilities && hostCapabilities.message === false) return;
      try {
        await rpcCallHost("ui/message", {
          role: "user",
          content: [{ type: "text", text }],
        });
      } catch {
        // 如果当前宿主界面不支持自动插入后续消息，用户手动回一句继续即可
      }
    }

    function escapeHtml(s) {
      return String(s || "")
        .replace(/&/g, "&amp;")
        .replace(/</g, "&lt;")
        .replace(/>/g, "&gt;")
        .replace(/"/g, "&quot;");
    }

    function formatAge(ts, nowMs) {
      if (!ts) return "从未通信";
      const diffSec = Math.max(0, Math.floor(((nowMs || Date.now()) - ts) / 1000));
      if (diffSec < 3) return "刚刚";
      if (diffSec < 60) return diffSec + " 秒前";
      const min = Math.floor(diffSec / 60);
      if (min < 60) return min + " 分钟前";
      return Math.floor(min / 60) + " 小时前";
    }

    function render() {
      if (!state) return;
      document.querySelectorAll("#modeTabs .tab").forEach((btn) => {
        btn.classList.toggle("active", btn.dataset.mode === state.permissionMode);
      });
      const curMode = (state.modes || []).find((m) => m.id === state.permissionMode);
      document.getElementById("modeDesc").textContent = curMode
        ? "当前生效：" + curMode.label + " —— " + curMode.desc
        : "";
      document.getElementById("wsPath").textContent = state.workspaceDir || "-";

      const rt = state.runtime || {};
      const tasks = rt.activeTasks || [];
      const badge = document.getElementById("liveStateBadge");
      const badgeText = document.getElementById("liveStateText");
      const summaryEl = document.getElementById("liveSummary");
      const tasksEl = document.getElementById("liveTasks");
      const nowMs = rt.now || Date.now();
      const recentActive = rt.lastMcpRequestAt && (nowMs - rt.lastMcpRequestAt < 120000);

      if (tasks.length > 0) {
        badge.className = "status-pill working";
        badgeText.textContent = "正在工作中 (" + tasks.length + ")";
      } else if (recentActive) {
        badge.className = "status-pill connected";
        badgeText.textContent = "已连接 " + (rt.lastClientName || "Gemini");
      } else {
        badge.className = "status-pill";
        badgeText.textContent = rt.lastMcpRequestAt ? "空闲待命" : "等待首次连接";
      }

      const lastTool = rt.lastTool;
      const lastToolDesc = lastTool
        ? " · 最近完成：" + lastTool.title + " (" + lastTool.durationMs + "ms · " + lastTool.status + ")"
        : "";
      summaryEl.textContent =
        "客户端：" + (rt.lastClientName || "尚无") +
        " · 上次 MCP 通信：" + formatAge(rt.lastMcpRequestAt, nowMs) +
        " · 累计调用：" + (rt.totalToolCalls || 0) + " 次" + lastToolDesc;

      if (tasks.length === 0) {
        tasksEl.innerHTML = "";
      } else {
        tasksEl.innerHTML = tasks.map((t) =>
          '<div class="task-row">' +
            '<strong>⚡ ' + escapeHtml(t.title || t.toolName) + '</strong>' +
            ' · ' + escapeHtml(t.stage || "执行中") +
            ' · 已耗时 <strong>' + escapeHtml(String(t.elapsedSec || 0)) + 's</strong>' +
            (t.reportCount > 0 ? ' · 心跳 #' + escapeHtml(String(t.reportCount)) : '') +
            (t.target ? '<div class="kv" style="margin-top:2px;">目标：<code>' + escapeHtml(t.target) + '</code></div>' : '') +
          '</div>'
        ).join("");
      }

      const pendingBox = document.getElementById("pendingBox");
      const list = state.pendingApprovals || [];
      if (list.length === 0) {
        pendingBox.innerHTML = "";
      } else {
        pendingBox.innerHTML =
          '<div class="section alert">' +
          '<div class="sec-title"><span>⚠️ 待你审批的访问请求 (' + list.length + ')</span></div>' +
          list.map((item) =>
            '<div class="approval-card">' +
              '<div><strong>[' + escapeHtml(item.id) + ']</strong> 工具 <code>' + escapeHtml(item.toolName) + '</code> ' +
              (item.isWrite ? '（⚠️ 写入/修改）' : '（只读查看）') + '</div>' +
              '<div class="kv">' + escapeHtml(item.reason) + (item.summary ? ' · ' + escapeHtml(item.summary) : '') + '</div>' +
              '<div class="mono">' + escapeHtml(item.targetPath) + '</div>' +
              '<div class="btn-row">' +
                '<button class="btn btn-ok" data-act="approve_once" data-id="' + escapeHtml(item.id) + '">✅ 允许本次并继续</button>' +
                '<button class="btn btn-dir" data-act="approve_dir" data-id="' + escapeHtml(item.id) + '">📁 信任所在目录并继续</button>' +
                '<button class="btn btn-deny" data-act="deny" data-id="' + escapeHtml(item.id) + '">❌ 拒绝</button>' +
              '</div>' +
            '</div>'
          ).join("") +
          '</div>';
      }

      const trustedBox = document.getElementById("trustedBox");
      const dirs = state.trustedDirs || [];
      if (dirs.length === 0) {
        trustedBox.innerHTML = '<span class="kv">暂无额外信任目录（仅默认工作区免批）</span>';
      } else {
        trustedBox.innerHTML = dirs.map((d) =>
          '<span class="chip">' + escapeHtml(d.path) +
          ' <button class="btn btn-ghost" data-revoke="' + escapeHtml(d.path) + '" type="button">移除</button></span>'
        ).join("");
      }

      const snapBox = document.getElementById("snapshotsSection");
      if (BOOT.isLocalAdmin) {
        const snaps = state.recentSnapshots || [];
        if (snaps.length === 0) {
          snapBox.innerHTML =
            '<div class="section"><div class="sec-title"><span>📝 最近文件改动与预览</span></div><div class="kv">暂无文件修改或删除记录</div></div>';
        } else {
          snapBox.innerHTML =
            '<div class="section">' +
              '<div class="sec-title"><span>📝 最近文件改动与预览 (' + snaps.length + ')</span></div>' +
              '<div class="snap-list">' +
              snaps.map((s) =>
                '<div class="snap-item">' +
                  '<div style="min-width:0;flex:1;">' +
                    '<div style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap;"><code>' + escapeHtml(s.displayPath) + '</code></div>' +
                    '<div class="kv">' + escapeHtml(s.tool) + ' · ' + escapeHtml(s.id) + (s.reverted ? ' · 已撤销' : '') + '</div>' +
                  '</div>' +
                  '<div style="display:flex;gap:6px;flex-shrink:0;">' +
                    '<button class="btn btn-ghost" data-preview-snap="' + escapeHtml(s.id) + '" type="button">预览改动</button>' +
                    (s.reverted ? '' : '<button class="btn btn-ghost" data-undo-snap="' + escapeHtml(s.id) + '" type="button">撤销</button>') +
                  '</div>' +
                '</div>'
              ).join("") +
              '</div>' +
              '<div id="snapDiffBox"></div>' +
            '</div>';
          if (currentDiffPreview) renderDiffBox(currentDiffPreview);
        }
      } else {
        snapBox.innerHTML = "";
      }

      const localPinBox = document.getElementById("localPinSection");
      if (BOOT.isLocalAdmin && state.localAuthInfo) {
        const info = state.localAuthInfo;
        localPinBox.innerHTML =
          '<div class="section">' +
            '<div class="sec-title"><span>🔑 后台常驻连接信息 (仅本机可见)</span>' +
              '<button class="btn btn-ghost" id="resetPinBtn" type="button">刷新一次性 PIN</button>' +
            '</div>' +
            '<div class="kv">Gemini 固定入口：<code>' + escapeHtml(info.publicMcpUrl) + '</code></div>' +
            '<div class="kv" style="margin-top:4px;">备用一次性授权 PIN：<strong>' +
              (info.pinLocked ? '已锁定（请点击右上角刷新）' : escapeHtml(info.activePin)) +
            '</strong></div>' +
          '</div>';
      } else {
        localPinBox.innerHTML = "";
      }
      reportSize();
    }

    document.getElementById("modeTabs").addEventListener("click", async (e) => {
      const btn = e.target.closest(".tab");
      if (!btn) return;
      const mode = btn.dataset.mode;
      try {
        const out = await sendAction({ action: "set_mode", mode });
        state = out.snapshot;
        render();
        showToast(out.message);
      } catch (err) {
        showToast(err.message, true);
      }
    });

    document.getElementById("pendingBox").addEventListener("click", async (e) => {
      const btn = e.target.closest("button[data-act]");
      if (!btn) return;
      btn.disabled = true;
      const act = btn.dataset.act;
      const id = btn.dataset.id;
      try {
        const out = await sendAction({ action: act, approval_id: id });
        state = out.snapshot;
        render();
        showToast(out.message);
        if (act === "approve_once" || act === "approve_dir") {
          await notifyModelFollowup(
            "我已在面板中批准了请求 #" + id + "（" + out.approval.toolName + " -> " + out.approval.targetPath + "），请立即继续执行刚才的操作。"
          );
        }
      } catch (err) {
        btn.disabled = false;
        showToast(err.message, true);
      }
    });

    document.getElementById("trustedBox").addEventListener("click", async (e) => {
      const btn = e.target.closest("button[data-revoke]");
      if (!btn) return;
      try {
        const out = await sendAction({ action: "revoke_trusted_dir", dir: btn.dataset.revoke });
        state = out.snapshot;
        render();
        showToast(out.message);
      } catch (err) {
        showToast(err.message, true);
      }
    });

    function renderDiffBox(p) {
      const diffEl = document.getElementById("snapDiffBox");
      if (!diffEl) return;
      if (!p || p.empty) {
        diffEl.innerHTML = '<div class="kv" style="margin-top:8px;">' + escapeHtml((p && p.message) || "无可预览内容") + '</div>';
        return;
      }
      const rows = (p.lines || []).map((ln) => {
        const prefix = ln.type === "add" ? "+ " : (ln.type === "del" ? "- " : (ln.type === "ctx" ? "  " : ""));
        return '<div class="diff-line ' + escapeHtml(ln.type) + '">' + escapeHtml(prefix + ln.text) + '</div>';
      }).join("");
      diffEl.innerHTML =
        '<div style="margin-top:8px;" class="kv"><strong>' + escapeHtml(p.displayPath) + '</strong> · ' +
        escapeHtml(p.summaryText || "") + (p.note ? ' · ' + escapeHtml(p.note) : '') + '</div>' +
        '<div class="diff-box">' + (rows || '<div class="diff-line ctx">(无文本行差异)</div>') + '</div>';
    }

    document.getElementById("snapshotsSection").addEventListener("click", async (e) => {
      const prevBtn = e.target.closest("button[data-preview-snap]");
      if (prevBtn) {
        const sid = prevBtn.dataset.previewSnap;
        try {
          const out = await sendAction({ action: "preview_snapshot", snapshot_id: sid });
          currentDiffPreview = out.preview;
          renderDiffBox(currentDiffPreview);
        } catch (err) {
          showToast(err.message, true);
        }
        return;
      }
      const undoBtn = e.target.closest("button[data-undo-snap]");
      if (undoBtn) {
        const sid = undoBtn.dataset.undoSnap;
        try {
          const out = await sendAction({ action: "undo_snapshot", snapshot_id: sid });
          currentDiffPreview = null;
          state = out.snapshot;
          render();
          showToast(out.message);
        } catch (err) {
          showToast(err.message, true);
        }
      }
    });

    document.getElementById("localPinSection").addEventListener("click", async (e) => {
      const btn = e.target.closest("#resetPinBtn");
      if (!btn) return;
      try {
        const out = await sendAction({ action: "reset_pin" });
        state = out.snapshot;
        render();
        showToast(out.message);
      } catch (err) {
        showToast(err.message, true);
      }
    });

    document.getElementById("refreshBtn").addEventListener("click", async () => {
      try {
        const out = await sendAction({ action: "get_state" });
        state = out.snapshot;
        render();
        showToast("已同步最新状态");
      } catch (err) {
        showToast(err.message, true);
      }
    });

    if (BOOT.isLocalAdmin) {
      render();
      setInterval(async () => {
        try {
          const out = await sendAction({ action: "get_state" });
          state = out.snapshot;
          render();
        } catch {}
      }, 1500);
    } else {
      window.addEventListener("message", (ev) => {
        if (ev.source !== window.parent) return;
        const msg = ev.data;
        if (!msg || typeof msg !== "object" || msg.jsonrpc !== "2.0") return;

        if (msg.id !== undefined && !msg.method) {
          const waiter = pendingRpc.get(msg.id);
          if (waiter) {
            clearTimeout(waiter.timer);
            pendingRpc.delete(msg.id);
            if (msg.error) waiter.reject(new Error(msg.error.message || "RPC Error"));
            else waiter.resolve(msg.result);
          }
          return;
        }

        if (msg.method === "ping" && msg.id !== undefined) {
          window.parent.postMessage({ jsonrpc: "2.0", id: msg.id, result: {} }, "*");
          return;
        }

        if (msg.method === "ui/resource-teardown" && msg.id !== undefined) {
          window.parent.postMessage({ jsonrpc: "2.0", id: msg.id, result: {} }, "*");
          return;
        }

        if (msg.method === "ui/notifications/host-context-changed") {
          applyHostStyles(msg.params);
          return;
        }

        if (msg.method === "ui/notifications/tool-result") {
          const payload = msg.params && msg.params.structuredContent
            ? msg.params.structuredContent
            : (msg.params && msg.params.result && msg.params.result.structuredContent);
          if (payload) {
            state = payload.snapshot || payload;
            render();
          }
        }
      });

      (async () => {
        try {
          const initRes = await rpcCallHost("ui/initialize", {
            protocolVersion: "2026-01-26",
            appInfo: { name: "LocalFS Permission Panel", version: "0.5.0" },
            appCapabilities: {},
          });
          hostCapabilities = (initRes && initRes.hostCapabilities) || {};
          applyHostStyles(initRes && initRes.hostContext);
          window.parent.postMessage({ jsonrpc: "2.0", method: "ui/notifications/initialized", params: {} }, "*");
          if (!state) {
            const out = await sendAction({ action: "get_state" });
            state = out.snapshot;
            render();
          }
          if (typeof ResizeObserver !== "undefined") {
            new ResizeObserver(() => reportSize()).observe(document.body);
          }
        } catch (err) {
          document.getElementById("modeDesc").textContent = "面板握手提示: " + err.message;
        }
      })();
    }
  </script>
</body>
</html>`;
}

// ============================================================
// 7. Strict OAuth 2.1 + PKCE (S256 Mandatory) + RFC 8707 + Encrypted Persistence
// ============================================================
const oauthClients = new Map();
const authCodes = new Map();
const accessTokens = new Map();
const refreshTokens = new Map();
const authorizeCsrfTokens = new Map();
const mcpSessions = new Map();
const revokedSessions = new Map();

let activePin = CONFIG.initialPin;
let pinFailedAttempts = 0;
const MAX_PIN_ATTEMPTS = 5;

function persistOAuthState() {
  const now = Date.now();
  const clientsArr = Array.from(oauthClients.values());
  const accessArr = Array.from(accessTokens.entries())
    .filter(([, v]) => v.expiresAt > now)
    .map(([k, v]) => [k, v]);
  const refreshArr = Array.from(refreshTokens.entries())
    .filter(([, v]) => v.expiresAt > now)
    .map(([k, v]) => [k, v]);
  saveEncryptedJson(OAUTH_STATE_PATH, {
    clients: clientsArr,
    accessTokens: accessArr,
    refreshTokens: refreshArr,
  });
}

function restoreOAuthState() {
  const saved = loadEncryptedJson(OAUTH_STATE_PATH);
  if (!saved) return;
  const now = Date.now();
  if (Array.isArray(saved.clients)) {
    for (const c of saved.clients) {
      if (c && c.client_id) setBoundedMap(oauthClients, c.client_id, c, 100);
    }
  }
  if (Array.isArray(saved.accessTokens)) {
    for (const [token, rec] of saved.accessTokens) {
      if (token && rec && rec.expiresAt > now) {
        setBoundedMap(accessTokens, token, rec, 200);
      }
    }
  }
  if (Array.isArray(saved.refreshTokens)) {
    for (const [token, rec] of saved.refreshTokens) {
      if (token && rec && rec.expiresAt > now) {
        setBoundedMap(refreshTokens, token, rec, 200);
      }
    }
  }
}

restoreOAuthState();

function isLoopbackHost(hostname) {
  return hostname === "127.0.0.1" || hostname === "localhost" || hostname === "[::1]";
}

function isAllowedRedirectUri(uriStr) {
  if (typeof uriStr !== "string" || uriStr.length > 1024) return false;
  let parsed;
  try {
    parsed = new URL(uriStr);
  } catch {
    return false;
  }
  if (parsed.username || parsed.password || parsed.hash) return false;
  if (isLoopbackHost(parsed.hostname)) {
    return parsed.protocol === "http:" || parsed.protocol === "https:";
  }
  if (parsed.protocol !== "https:") return false;
  return CONFIG.allowedRedirectHosts.has(parsed.hostname.toLowerCase());
}

function isValidResourceIndicator(resourceParam, expectedOrigin) {
  if (!resourceParam) return true;
  let parsed;
  try {
    parsed = new URL(String(resourceParam));
  } catch {
    return false;
  }
  if (parsed.hash) return false;
  const normalized = `${parsed.origin}${parsed.pathname.replace(/\/+$/, "")}`;
  return normalized === expectedOrigin || normalized === `${expectedOrigin}/mcp`;
}

function isValidPkceChallenge(challenge) {
  return typeof challenge === "string" && /^[A-Za-z0-9\-._~=]{16,256}$/.test(challenge);
}

function verifyPkceS256(verifier, expectedChallenge) {
  if (typeof verifier !== "string" || verifier.length < 16 || verifier.length > 256) {
    return false;
  }
  if (!isValidPkceChallenge(expectedChallenge)) {
    return false;
  }
  const cleanExpected = expectedChallenge.replace(/=+$/, "");
  const digest = crypto.createHash("sha256").update(verifier, "utf8").digest("base64url");
  return safeEqual(digest, cleanExpected);
}

// ============================================================
// 8. HTTP Security, Origin Validation & JSON-RPC 2.0 Handler
// ============================================================
const SUPPORTED_MCP_VERSIONS = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

function isTrustedOriginUrl(originStr) {
  let parsed;
  try {
    parsed = new URL(originStr);
  } catch {
    return null;
  }
  const host = parsed.hostname.toLowerCase();
  const originLower = parsed.origin.toLowerCase();
  if (
    originLower === CONFIG.publicOrigin.toLowerCase() ||
    originLower === `http://127.0.0.1:${CONFIG.port}` ||
    originLower === `http://localhost:${CONFIG.port}` ||
    (parsed.protocol === "https:" &&
      (host === "gemini.google.com" ||
        host.endsWith(".google.com") ||
        host.endsWith(".googleusercontent.com")))
  ) {
    return parsed.origin;
  }
  return null;
}

function checkRequestOrigin(req, pathname, method) {
  const reqOrigin = req.headers.origin;
  // 服务端到服务端请求（如 Google 后端调用 /mcp 或 /oauth/token）不带 Origin 头，直接放行
  if (!reqOrigin) return { allowed: true, corsOrigin: null };

  // 顶层页面导航与公开只读元数据端点：允许浏览器从重定向链路（包括 Origin: null）打开授权页
  if (
    method === "GET" &&
    (pathname === "/oauth/authorize" ||
      pathname === "/health" ||
      pathname.startsWith("/.well-known/"))
  ) {
    const trusted = reqOrigin === "null" ? null : isTrustedOriginUrl(reqOrigin);
    return { allowed: true, corsOrigin: trusted };
  }

  // OAuth 授权表单 POST 提交：已受一次性 192-bit csrf_token 强保护；
  // 浏览器从跨域重定向打开页面再提交表单时可能发送 Origin: "null"，应予允许但拒绝明确外部恶意域
  if (method === "POST" && pathname === "/oauth/authorize") {
    if (reqOrigin === "null") {
      return { allowed: true, corsOrigin: null };
    }
    const trusted = isTrustedOriginUrl(reqOrigin);
    return { allowed: Boolean(trusted), corsOrigin: trusted };
  }

  // 核心 API 端点 (/mcp, /oauth/register, /oauth/token)：严格拒绝未知跨域网页与 null origin（防 DNS Rebinding）
  if (reqOrigin === "null") {
    return { allowed: false, corsOrigin: null };
  }
  const trusted = isTrustedOriginUrl(reqOrigin);
  return { allowed: Boolean(trusted), corsOrigin: trusted };
}

function buildSecurityHeaders(req, extraHeaders = {}, corsOrigin = null) {
  const headers = {
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Cache-Control": "no-store",
    ...extraHeaders,
  };
  if (typeof corsOrigin === "string" && corsOrigin) {
    headers["Access-Control-Allow-Origin"] = corsOrigin;
    headers["Vary"] = "Origin";
    headers["Access-Control-Allow-Headers"] =
      "Authorization, Content-Type, Accept, Mcp-Session-Id, MCP-Protocol-Version";
    headers["Access-Control-Allow-Methods"] = "GET, POST, DELETE, OPTIONS";
    headers["Access-Control-Expose-Headers"] = "Mcp-Session-Id, WWW-Authenticate";
  }
  return headers;
}

function sendJson(req, res, status, data, extraHeaders = {}, corsOrigin = null) {
  const body = JSON.stringify(data);
  res.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    ...buildSecurityHeaders(req, extraHeaders, corsOrigin),
  });
  res.end(body);
}

function readBody(req, maxBytes = 4 * 1024 * 1024) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on("data", (chunk) => {
      size += chunk.length;
      if (size > maxBytes) {
        reject(new Error("Request body exceeds limit"));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", () => resolve(Buffer.concat(chunks).toString("utf8")));
    req.on("error", reject);
  });
}

function extractBearerToken(req) {
  const auth = req.headers.authorization || "";
  if (auth.startsWith("Bearer ")) {
    return auth.slice(7).trim();
  }
  return null;
}

function renderAuthorizePage(params, csrfToken, errorMsg = "", isLocked = false) {
  const esc = (s) =>
    String(s || "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");

  return `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>授权本地文件 MCP 服务</title>
  <style>
    body { font-family: system-ui, -apple-system, sans-serif; background: #0f1117; color: #e6edf3; display: flex; align-items: center; justify-content: center; min-height: 100vh; margin: 0; padding: 16px; }
    .card { background: #161b22; border: 1px solid #30363d; border-radius: 14px; padding: 28px; width: 100%; max-width: 440px; box-shadow: 0 12px 32px rgba(0,0,0,0.45); }
    h1 { font-size: 19px; margin: 0 0 10px; }
    p { font-size: 13px; color: #9ca3af; line-height: 1.6; }
    .box { background: #0d1117; border: 1px solid #30363d; border-radius: 8px; padding: 10px 12px; font-family: Consolas, monospace; font-size: 12px; color: #7ee787; word-break: break-all; margin: 12px 0; }
    label { display: block; font-size: 13px; margin-bottom: 6px; color: #c9d1d9; }
    input[type=password] { width: 100%; box-sizing: border-box; padding: 10px 12px; border-radius: 8px; border: 1px solid #30363d; background: #0d1117; color: #fff; font-size: 18px; letter-spacing: 4px; text-align: center; }
    button { margin-top: 16px; width: 100%; padding: 11px; border: 0; border-radius: 8px; background: #2563eb; color: #fff; font-size: 14px; font-weight: 600; cursor: pointer; }
    button:disabled { opacity: 0.45; cursor: not-allowed; }
    .err { color: #f87171; font-size: 13px; margin-top: 10px; }
  </style>
</head>
<body>
  <div class="card">
    <h1>🔐 Gemini 连接授权确认 (OAuth 2.1 + PKCE)</h1>
    <p>客户端 <strong>${esc(params.client_name || params.client_id)}</strong> 请求连接本地文件 MCP 服务。</p>
    <div class="box">回调安全域名：${esc(new URL(params.redirect_uri).origin)}<br/>当前权限模式：${esc(PERMISSION_MODES[currentPermissionMode].label)}</div>
    <form method="POST" action="/oauth/authorize">
      <input type="hidden" name="csrf_token" value="${esc(csrfToken)}" />
      <label for="pin">请输入本机终端显示的一次性 6 位 PIN 口令：</label>
      <input id="pin" name="pin" type="password" inputmode="numeric" pattern="\\d{6}" maxlength="6" autocomplete="off" ${isLocked ? "disabled" : "required autofocus"} placeholder="••••••" />
      ${errorMsg ? `<div class="err">${esc(errorMsg)}</div>` : ""}
      <button type="submit" ${isLocked ? "disabled" : ""}>确认单次授权并销毁此 PIN</button>
    </form>
  </div>
</body>
</html>`;
}

async function handleJsonRpcMessage(msg, rpcContext = {}) {
  if (!msg || typeof msg !== "object" || msg.jsonrpc !== "2.0" || typeof msg.method !== "string") {
    return {
      jsonrpc: "2.0",
      id: msg?.id ?? null,
      error: { code: -32600, message: "Invalid JSON-RPC 2.0 Request" },
    };
  }

  const { id, method, params } = msg;
  lastMcpRequestAt = Date.now();

  // JSON-RPC Notifications (no id)
  if (id === undefined) {
    if (method === "notifications/initialized") {
      console.log("[MCP] 客户端已确认就绪 (notifications/initialized)");
    } else {
      console.log(`[MCP] 收到客户端通知: ${method}`);
    }
    notifyOverlay("activity");
    return null;
  }

  try {
    switch (method) {
      case "initialize": {
        const requestedVersion = String(params?.protocolVersion || "2025-06-18");
        const negotiatedVersion = SUPPORTED_MCP_VERSIONS.includes(requestedVersion)
          ? requestedVersion
          : SUPPORTED_MCP_VERSIONS[0];
        lastHandshakeAt = Date.now();
        lastClientName = String(params?.clientInfo?.name || "unknown");
        lastProtocolVersion = negotiatedVersion;
        console.log(
          `[MCP] 收到客户端握手 (initialize): client=${lastClientName} version=${requestedVersion} -> ${negotiatedVersion}`
        );
        notifyOverlay("activity");

        return {
          jsonrpc: "2.0",
          id,
          result: {
            protocolVersion: negotiatedVersion,
            capabilities: {
              tools: { listChanged: false },
              resources: { subscribe: false, listChanged: false },
              logging: {},
            },
            serverInfo: {
              name: "local-fs-mcp",
              version: "0.5.0",
            },
            instructions:
              "已连接到受三档权限保护的本地文件 MCP 服务。跨工作区或受限写操作会自动在用户输入框正上方弹出实时审批悬浮条并在点击允许后当场返回结果；当用户主动要求查看或切换【只读模式 / 自主处理 / 完全放行】权限选项卡时，请调用 open_permission_panel 工具。",
          },
        };
      }

      case "ping":
        notifyOverlay("activity");
        return { jsonrpc: "2.0", id, result: {} };

      case "resources/list":
        return {
          jsonrpc: "2.0",
          id,
          result: {
            resources: [
              {
                uri: PANEL_RESOURCE_URI,
                name: "本地文件 MCP 权限与审批控制面板",
                description: "提供三档权限选项卡（只读/自主处理/完全放行）与越界访问实时审批界面。",
                mimeType: "text/html;profile=mcp-app",
                _meta: { ui: { prefersBorder: true } },
              },
            ],
          },
        };

      case "resources/read": {
        const uri = String(params?.uri || "");
        if (uri !== PANEL_RESOURCE_URI) {
          return {
            jsonrpc: "2.0",
            id,
            error: { code: -32602, message: `Unknown resource URI: ${uri}` },
          };
        }
        return {
          jsonrpc: "2.0",
          id,
          result: {
            contents: [
              {
                uri: PANEL_RESOURCE_URI,
                mimeType: "text/html;profile=mcp-app",
                text: buildUnifiedControlHtml({ isLocalAdmin: false }),
                _meta: { ui: { prefersBorder: true } },
              },
            ],
          },
        };
      }

      case "tools/list":
        console.log(`[MCP] 已向 Gemini 同步工具列表 (共 ${TOOLS.length} 项) — 连接已生效！`);
        notifyOverlay("activity");
        return {
          jsonrpc: "2.0",
          id,
          result: { tools: TOOLS },
        };

      case "tools/call": {
        const toolName = String(params?.name || "");
        const toolArgs = params?.arguments || {};
        const progressToken = params?._meta?.progressToken;
        const isInternalUiCall = toolName === "ui_apply_decision";

        const sendClientProgress = (progress, message) => {
          if (typeof rpcContext.emitProgress === "function") {
            rpcContext.emitProgress({
              progressToken,
              progress,
              message,
            });
          }
        };

        let task = null;
        if (!isInternalUiCall) {
          totalToolCalls += 1;
          const targetHint = String(
            toolArgs?.path ||
              toolArgs?.command ||
              toolArgs?.query ||
              (toolArgs?.source_path ? `${toolArgs.source_path} -> ${toolArgs.destination_path || ""}` : "") ||
              (toolArgs?.left_path ? `${toolArgs.left_path} <> ${toolArgs.right_path || ""}` : "") ||
              (Array.isArray(toolArgs?.paths) ? `${toolArgs.paths[0] || ""} (+${toolArgs.paths.length})` : "") ||
              ""
          );
          task = beginActiveTask({
            toolName,
            target: targetHint,
            stage: "正在执行",
            onProgress: ({ task: t, elapsedSec, message }) => {
              sendClientProgress(t.reportCount, `${message} (第 ${t.reportCount} 次心跳)`);
            },
          });
        }

        const toolContext = {
          onStageChange: (stage, target) => {
            if (!task) return;
            updateActiveTask(task.id, {
              stage,
              ...(target ? { target: String(target).slice(0, 140) } : {}),
            });
          },
          onOutputBytes: (bytes) => {
            if (!task) return;
            task.outputBytes = bytes;
          },
        };

        // 支持多文件/双路径工具（如 move_file、compare_files、read_multiple_files）连续多步实时审批链
        const MAX_APPROVAL_CHAIN = 25;
        for (let attempt = 0; attempt <= MAX_APPROVAL_CHAIN; attempt++) {
          try {
            const callResult = await executeMcpTool(toolName, toolArgs, toolContext);
            if (task) endActiveTask(task.id, { status: callResult?.isError ? "error" : "ok" });
            return {
              jsonrpc: "2.0",
              id,
              result: callResult,
            };
          } catch (toolErr) {
            if (toolErr instanceof ApprovalRequiredError && attempt < MAX_APPROVAL_CHAIN) {
              const ap = toolErr.approval;
              // 当本机原生输入框悬浮窗在线时，立即在 Gemini 输入框正上方弹出卡片并挂起等待用户点击！
              if (isOverlayDaemonOnline()) {
                if (task) {
                  updateActiveTask(task.id, {
                    stage: "等待本机悬浮窗审批",
                    target: formatDisplayPath(ap.targetPath),
                  });
                }
                notifyOverlay("show_approval", ap.id);
                sendClientProgress(attempt, `等待用户在本机悬浮窗确认审批 #${ap.id} (${ap.toolName})`);
                console.log(`[悬浮窗唤醒] 已在输入框上方弹出审批 #${ap.id}，正在等待用户点击...`);
                const decision = await waitForApprovalDecision(ap.id, 55_000);
                if (decision === "approved") {
                  if (task) {
                    updateActiveTask(task.id, { stage: "已获批，继续执行" });
                  }
                  sendClientProgress(attempt + 1, `已获得用户放行 #${ap.id}，正在继续执行 ${toolName}...`);
                  continue;
                }
                if (decision === "denied") {
                  if (task) endActiveTask(task.id, { status: "denied", error: "用户拒绝" });
                  return {
                    jsonrpc: "2.0",
                    id,
                    result: {
                      content: [
                        {
                          type: "text",
                          text: `操作已取消：用户在输入框上方的权限弹窗中点击了【拒绝】（目标路径：${ap.targetPath}）。`,
                        },
                      ],
                      isError: true,
                    },
                  };
                }
                if (task) endActiveTask(task.id, { status: "timeout", error: "审批等待超时" });
              } else if (task) {
                endActiveTask(task.id, { status: "approval_needed", error: "需要本机审批" });
              }

              // 无悬浮窗在线或等待超时兜底
              return {
                jsonrpc: "2.0",
                id,
                result: {
                  content: [
                    {
                      type: "text",
                      text:
                        `⏸️ [需要用户审批 #${ap.id}]\n` +
                        `原因：${ap.reason}\n` +
                        `请求操作：${ap.toolName} -> ${ap.targetPath}\n` +
                        `审批弹窗已超时或未响应，请告知用户点击输入框上方弹窗（或访问 http://127.0.0.1:${CONFIG.adminPort}）放行后重试。`,
                    },
                  ],
                  isError: true,
                },
              };
            }
            if (task) endActiveTask(task.id, { status: "error", error: toolErr.message });
            return {
              jsonrpc: "2.0",
              id,
              result: {
                content: [{ type: "text", text: `错误: ${toolErr.message}` }],
                isError: true,
              },
            };
          }
        }
      }

      default:
        return {
          jsonrpc: "2.0",
          id,
          error: {
            code: -32601,
            message: `Method not found: ${method}`,
          },
        };
    }
  } catch (err) {
    return {
      jsonrpc: "2.0",
      id,
      error: {
        code: -32603,
        message: err.message,
      },
    };
  }
}

// ============================================================
// 9. Public-Facing MCP + OAuth 2.1 Server (127.0.0.1:8787)
// ============================================================
function resolveEffectiveOrigin(req) {
  const hostHeader = String(req.headers.host || "").toLowerCase();
  const isProxied = Boolean(
    req.headers["x-forwarded-proto"] || req.headers["tailscale-funnel-request"]
  );
  if (
    !isProxied &&
    (hostHeader.startsWith("127.0.0.1:") || hostHeader.startsWith("localhost:"))
  ) {
    return `http://${hostHeader}`;
  }
  return CONFIG.publicOrigin;
}

const mcpServer = http.createServer(async (req, res) => {
  try {
    const urlObj = new URL(req.url || "/", `http://${req.headers.host || "localhost"}`);
    const pathname = urlObj.pathname;
    const effectiveOrigin = resolveEffectiveOrigin(req);
    const clientIp = getClientKey(req);

    if (pathname !== "/health") {
      console.log(
        `[HTTP] ${req.method} ${pathname}${req.headers.origin ? ` (origin=${req.headers.origin})` : ""}`
      );
    }

    // MCP Streamable HTTP 规范强制要求：校验传入 Origin 请求头防止 DNS Rebinding 与跨站攻击
    const originResult = checkRequestOrigin(req, pathname, req.method || "GET");
    if (!originResult.allowed) {
      console.warn(`[Origin 拦截] method=${req.method} path=${pathname} origin=${req.headers.origin}`);
      return sendJson(req, res, 403, {
        error: "forbidden_origin",
        error_description: "Untrusted Origin header rejected",
      });
    }
    const corsOrigin = originResult.corsOrigin;

    if (req.method === "OPTIONS") {
      res.writeHead(204, buildSecurityHeaders(req, {}, corsOrigin));
      res.end();
      return;
    }

    // 脱敏健康检查（绝不暴露本机目录路径）
    if (req.method === "GET" && pathname === "/health") {
      return sendJson(req, res, 200, { status: "ok" });
    }

    // RFC 9728 Protected Resource Metadata
    if (
      req.method === "GET" &&
      (pathname === "/.well-known/oauth-protected-resource" ||
        pathname === "/.well-known/oauth-protected-resource/mcp")
    ) {
      return sendJson(req, res, 200, {
        resource: `${effectiveOrigin}/mcp`,
        authorization_servers: [effectiveOrigin],
        bearer_methods_supported: ["header"],
        scopes_supported: ["mcp:tools"],
      });
    }

    // RFC 8414 Authorization Server Metadata (严格仅支持 S256 PKCE)
    if (
      req.method === "GET" &&
      (pathname === "/.well-known/oauth-authorization-server" ||
        pathname === "/.well-known/openid-configuration")
    ) {
      return sendJson(req, res, 200, {
        issuer: effectiveOrigin,
        authorization_endpoint: `${effectiveOrigin}/oauth/authorize`,
        token_endpoint: `${effectiveOrigin}/oauth/token`,
        registration_endpoint: `${effectiveOrigin}/oauth/register`,
        response_types_supported: ["code"],
        grant_types_supported: ["authorization_code", "refresh_token"],
        code_challenge_methods_supported: ["S256"],
        token_endpoint_auth_methods_supported: [
          "none",
          "client_secret_post",
          "client_secret_basic",
        ],
        scopes_supported: ["mcp:tools"],
      });
    }

    // RFC 7591 Dynamic Client Registration (带速率限制 + Google 官方回调白名单强制校验)
    if (req.method === "POST" && pathname === "/oauth/register") {
      if (!checkRateLimit(`reg:${clientIp}`, 15, 60_000)) {
        return sendJson(req, res, 429, { error: "too_many_requests" });
      }
      const raw = await readBody(req, 64 * 1024);
      let body;
      try {
        body = raw ? JSON.parse(raw) : {};
      } catch {
        return sendJson(req, res, 400, { error: "invalid_client_metadata" });
      }

      const redirectUris = Array.isArray(body.redirect_uris) ? body.redirect_uris : [];
      if (redirectUris.length === 0 || redirectUris.length > 10) {
        return sendJson(req, res, 400, {
          error: "invalid_redirect_uri",
          error_description: "redirect_uris must be a non-empty array",
        });
      }
      for (const u of redirectUris) {
        if (!isAllowedRedirectUri(u)) {
          return sendJson(req, res, 400, {
            error: "invalid_redirect_uri",
            error_description: `Disallowed redirect_uri host or scheme: ${u}`,
          });
        }
      }

      const authMethod = ["none", "client_secret_post", "client_secret_basic"].includes(
        body.token_endpoint_auth_method
      )
        ? body.token_endpoint_auth_method
        : "none";
      const clientId = `mcp-${crypto.randomBytes(16).toString("hex")}`;
      const clientSecret =
        authMethod === "none" ? undefined : crypto.randomBytes(32).toString("hex");

      const record = {
        client_id: clientId,
        ...(clientSecret ? { client_secret: clientSecret } : {}),
        client_name: String(body.client_name || "Gemini MCP Client").slice(0, 80),
        redirect_uris: redirectUris,
        grant_types: ["authorization_code", "refresh_token"],
        response_types: ["code"],
        token_endpoint_auth_method: authMethod,
        client_id_issued_at: Math.floor(Date.now() / 1000),
      };
      setBoundedMap(oauthClients, clientId, record, 100);
      persistOAuthState();
      console.log(`[OAuth] 已验证回调白名单并注册客户端: ${record.client_name} (${clientId})`);
      return sendJson(req, res, 201, record);
    }

    // OAuth 2.1 Authorization Endpoint (GET)
    if (req.method === "GET" && pathname === "/oauth/authorize") {
      const p = Object.fromEntries(urlObj.searchParams.entries());
      const client = oauthClients.get(p.client_id || "");
      if (!client) {
        return sendJson(req, res, 400, {
          error: "invalid_request",
          error_description: "Unknown or unregistered client_id",
        });
      }
      if (!p.redirect_uri || !isAllowedRedirectUri(p.redirect_uri) || !client.redirect_uris.includes(p.redirect_uri)) {
        return sendJson(req, res, 400, {
          error: "invalid_request",
          error_description: "redirect_uri does not match registered whitelist",
        });
      }
      if ((p.response_type || "code") !== "code") {
        return sendJson(req, res, 400, {
          error: "unsupported_response_type",
          error_description: "Only response_type=code is supported",
        });
      }
      const hasChallenge = Boolean(p.code_challenge);
      const isConfidentialClient = Boolean(client.client_secret);
      // 公共客户端（无 client_secret）强制要求 PKCE S256；
      // 已注册的机密客户端（如 Google OAuth Broker）若携带 code_challenge 亦强制要求 S256（禁止 plain 降级）
      if (!hasChallenge && !isConfidentialClient) {
        return sendJson(req, res, 400, {
          error: "invalid_request",
          error_description: "Public clients must provide PKCE code_challenge (S256)",
        });
      }
      if (hasChallenge) {
        const method = p.code_challenge_method || "S256";
        if (method !== "S256" || !isValidPkceChallenge(p.code_challenge)) {
          return sendJson(req, res, 400, {
            error: "invalid_request",
            error_description: "PKCE requires valid code_challenge with code_challenge_method=S256",
          });
        }
      }
      if (!isValidResourceIndicator(p.resource, effectiveOrigin)) {
        return sendJson(req, res, 400, {
          error: "invalid_target",
          error_description: "Invalid RFC 8707 resource indicator",
        });
      }

      const csrfToken = crypto.randomBytes(24).toString("base64url");
      setBoundedMap(
        authorizeCsrfTokens,
        csrfToken,
        {
          client_id: client.client_id,
          client_name: client.client_name,
          redirect_uri: p.redirect_uri,
          state: p.state || "",
          code_challenge: p.code_challenge || "",
          scope: p.scope || "mcp:tools",
          resource: p.resource || `${effectiveOrigin}/mcp`,
          expiresAt: Date.now() + 10 * 60 * 1000,
        },
        100
      );

      // 注意：绝不在授权表单页设置 CSP form-action，因为 Chromium 会对表单 POST 后的整条多跳 302 链
      // （oauth-redirect.googleusercontent.com -> gemini.google.com）执行拦截导致回调静默中断！
      const isLocked = pinFailedAttempts >= MAX_PIN_ATTEMPTS;
      res.writeHead(200, {
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "no-store",
      });
      res.end(
        renderAuthorizePage(
          { ...p, client_name: client.client_name },
          csrfToken,
          isLocked ? "PIN 连续输错次数过多已自动锁定，请在本机安全管理台重置 PIN 或重启脚本。" : "",
          isLocked
        )
      );
      return;
    }

    // OAuth 2.1 Authorization Submit (POST)
    if (req.method === "POST" && pathname === "/oauth/authorize") {
      if (!checkRateLimit(`auth_post:${clientIp}`, 8, 60_000)) {
        return sendJson(req, res, 429, { error: "too_many_requests" });
      }
      const raw = await readBody(req, 32 * 1024);
      const form = Object.fromEntries(new URLSearchParams(raw).entries());
      const ctx = authorizeCsrfTokens.get(form.csrf_token || "");
      if (!ctx || ctx.expiresAt <= Date.now()) {
        return sendJson(req, res, 403, {
          error: "access_denied",
          error_description: "Invalid or expired authorization session (CSRF check failed)",
        });
      }

      if (pinFailedAttempts >= MAX_PIN_ATTEMPTS) {
        authorizeCsrfTokens.delete(form.csrf_token);
        return sendJson(req, res, 403, {
          error: "access_denied",
          error_description: "PIN locked due to repeated failed attempts",
        });
      }

      if (!safeEqual(String(form.pin || "").trim(), activePin)) {
        pinFailedAttempts += 1;
        const lockedNow = pinFailedAttempts >= MAX_PIN_ATTEMPTS;
        console.warn(`[安全告警] PIN 验证失败 (${pinFailedAttempts}/${MAX_PIN_ATTEMPTS})`);
        res.writeHead(403, {
          "Content-Type": "text/html; charset=utf-8",
          "Cache-Control": "no-store",
        });
        res.end(
          renderAuthorizePage(
            ctx,
            form.csrf_token,
            lockedNow
              ? "错误次数达到上限，当前 PIN 已销毁锁定！请在本机管理台重置或重启服务。"
              : `授权口令错误（剩余尝试次数：${MAX_PIN_ATTEMPTS - pinFailedAttempts}）`,
            lockedNow
          )
        );
        return;
      }

      // 授权成功：立即销毁本次 CSRF 会话，并轮换一次性 PIN（用后即焚）
      authorizeCsrfTokens.delete(form.csrf_token);
      pinFailedAttempts = 0;
      activePin = generateSecurePin();
      console.log(`[OAuth] PIN 单次授权成功！原 PIN 已自动作废，备用新 PIN 已刷新为: ${activePin}`);

      const code = crypto.randomBytes(32).toString("base64url");
      setBoundedMap(
        authCodes,
        code,
        {
          clientId: ctx.client_id,
          redirectUri: ctx.redirect_uri,
          codeChallenge: ctx.code_challenge,
          scope: ctx.scope,
          resource: ctx.resource,
          expiresAt: Date.now() + 3 * 60 * 1000,
        },
        100
      );

      const redirect = new URL(ctx.redirect_uri);
      redirect.searchParams.set("code", code);
      if (ctx.state) redirect.searchParams.set("state", ctx.state);
      res.writeHead(302, {
        Location: redirect.toString(),
        "Cache-Control": "no-store",
      });
      res.end();
      return;
    }

    // OAuth 2.1 Token Endpoint (POST)
    if (req.method === "POST" && pathname === "/oauth/token") {
      if (!checkRateLimit(`token:${clientIp}`, 20, 60_000)) {
        return sendJson(req, res, 429, { error: "too_many_requests" });
      }
      const raw = await readBody(req, 64 * 1024);
      const ct = req.headers["content-type"] || "";
      let body;
      try {
        body = ct.includes("application/json")
          ? JSON.parse(raw || "{}")
          : Object.fromEntries(new URLSearchParams(raw).entries());
      } catch {
        return sendJson(req, res, 400, { error: "invalid_request" });
      }

      let clientId = String(body.client_id || "");
      let clientSecret = String(body.client_secret || "");
      const authHeader = req.headers.authorization || "";
      if (/^Basic\s+/i.test(authHeader)) {
        const b64 = authHeader.replace(/^Basic\s+/i, "").trim();
        const decoded = Buffer.from(b64, "base64").toString("utf8");
        const idx = decoded.indexOf(":");
        if (idx >= 0) {
          const formDecode = (s) => decodeURIComponent(s.replace(/\+/g, "%20"));
          clientId = clientId || formDecode(decoded.slice(0, idx));
          clientSecret = clientSecret || formDecode(decoded.slice(idx + 1));
        }
      }

      const grantType = body.grant_type;
      if (grantType === "authorization_code") {
        const codeStr = String(body.code || "");
        const record = authCodes.get(codeStr);
        authCodes.delete(codeStr); // 单次授权码立即销毁

        if (!record || record.expiresAt <= Date.now()) {
          console.warn("[OAuth Token 拒绝] 授权码不存在或已过期");
          return sendJson(req, res, 400, {
            error: "invalid_grant",
            error_description: "Invalid or expired authorization code",
          });
        }

        const registered = oauthClients.get(record.clientId);
        if (!registered || (clientId && clientId !== record.clientId)) {
          console.warn(`[OAuth Token 拒绝] client_id 不匹配 (期望 ${record.clientId}, 收到 ${clientId})`);
          return sendJson(req, res, 401, {
            error: "invalid_client",
            error_description: "client_id mismatch",
          });
        }

        // 校验客户端凭据与 PKCE：
        // 1) 若请求提供了 client_secret，必须严格匹配注册密钥；
        // 2) 若注册为机密客户端但请求未传 client_secret，则只有当该授权码绑定并通过了强 PKCE S256 校验时才允许吗？不——
        //    为防止任何无 PKCE 绕过：若客户端未提供 client_secret，则当它注册了 client_secret 且无 PKCE 时直接 401，
        //    若注册了 client_secret 且未传 client_secret，同样要求必须携带正确 client_secret！
        if (registered.client_secret) {
          if (!clientSecret || !safeEqual(registered.client_secret, clientSecret)) {
            console.warn(`[OAuth Token 拒绝] client_secret 校验失败 (是否为空: ${!clientSecret})`);
            return sendJson(req, res, 401, {
              error: "invalid_client",
              error_description: "Valid client_secret required",
            });
          }
        }

        if (record.redirectUri && body.redirect_uri && body.redirect_uri !== record.redirectUri) {
          console.warn(`[OAuth Token 拒绝] redirect_uri 不一致 (${body.redirect_uri} vs ${record.redirectUri})`);
          return sendJson(req, res, 400, {
            error: "invalid_grant",
            error_description: "redirect_uri mismatch",
          });
        }

        // 公共客户端或携带了 codeChallenge 的授权码强制校验 PKCE S256
        if (record.codeChallenge || !registered.client_secret) {
          if (!verifyPkceS256(String(body.code_verifier || ""), record.codeChallenge)) {
            console.warn(
              `[OAuth Token 拒绝] PKCE S256 校验未通过 (verifier长度: ${String(body.code_verifier || "").length})`
            );
            return sendJson(req, res, 400, {
              error: "invalid_grant",
              error_description: "PKCE S256 verification failed",
            });
          }
        }

        if (body.resource && !isValidResourceIndicator(body.resource, effectiveOrigin)) {
          console.warn(`[OAuth Token 拒绝] resource 参数不匹配 (${body.resource})`);
          return sendJson(req, res, 400, {
            error: "invalid_target",
            error_description: "Invalid resource indicator",
          });
        }

        const accessToken = crypto.randomBytes(32).toString("base64url");
        const refreshToken = crypto.randomBytes(32).toString("base64url");
        const expiresIn = 86400;
        setBoundedMap(
          accessTokens,
          accessToken,
          {
            clientId: record.clientId,
            scope: record.scope,
            resource: record.resource,
            expiresAt: Date.now() + expiresIn * 1000,
          },
          200
        );
        setBoundedMap(
          refreshTokens,
          refreshToken,
          {
            clientId: record.clientId,
            scope: record.scope,
            resource: record.resource,
            expiresAt: Date.now() + 30 * 86400 * 1000,
          },
          200
        );
        persistOAuthState();
        console.log(`[OAuth] 已签发并加密持久化 Access Token & Refresh Token`);

        return sendJson(req, res, 200, {
          access_token: accessToken,
          token_type: "Bearer",
          expires_in: expiresIn,
          refresh_token: refreshToken,
          scope: record.scope,
        });
      }

      if (grantType === "refresh_token") {
        const oldRefresh = String(body.refresh_token || "");
        const rec = refreshTokens.get(oldRefresh);
        refreshTokens.delete(oldRefresh); // OAuth 2.1 Refresh Token Rotation: 单次使用立即轮换

        if (!rec || rec.expiresAt <= Date.now()) {
          persistOAuthState();
          return sendJson(req, res, 400, {
            error: "invalid_grant",
            error_description: "Invalid or expired refresh token",
          });
        }

        const registered = oauthClients.get(rec.clientId);
        if (!registered || (clientId && clientId !== rec.clientId)) {
          return sendJson(req, res, 401, { error: "invalid_client" });
        }
        if (registered.client_secret) {
          if (!clientSecret || !safeEqual(registered.client_secret, clientSecret)) {
            return sendJson(req, res, 401, { error: "invalid_client" });
          }
        }

        const newAccessToken = crypto.randomBytes(32).toString("base64url");
        const newRefreshToken = crypto.randomBytes(32).toString("base64url");
        const expiresIn = 86400;
        setBoundedMap(
          accessTokens,
          newAccessToken,
          {
            clientId: rec.clientId,
            scope: rec.scope,
            resource: rec.resource,
            expiresAt: Date.now() + expiresIn * 1000,
          },
          200
        );
        setBoundedMap(
          refreshTokens,
          newRefreshToken,
          {
            clientId: rec.clientId,
            scope: rec.scope,
            resource: rec.resource,
            expiresAt: Date.now() + 30 * 86400 * 1000,
          },
          200
        );
        persistOAuthState();

        return sendJson(req, res, 200, {
          access_token: newAccessToken,
          token_type: "Bearer",
          expires_in: expiresIn,
          refresh_token: newRefreshToken,
          scope: rec.scope,
        });
      }

      return sendJson(req, res, 400, { error: "unsupported_grant_type" });
    }

    // MCP Streamable HTTP Endpoint (/mcp)
    if (pathname === "/mcp") {
      lastHttpRequestAt = Date.now();
      const token = extractBearerToken(req);
      const tokenRecord = token ? accessTokens.get(token) : null;
      if (!tokenRecord || tokenRecord.expiresAt <= Date.now()) {
        if (token) accessTokens.delete(token);
        return sendJson(
          req,
          res,
          401,
          { error: "unauthorized", message: "Valid Bearer token required" },
          {
            "WWW-Authenticate": `Bearer realm="local-fs-mcp", resource_metadata="${effectiveOrigin}/.well-known/oauth-protected-resource"`,
          }
        );
      }

      if (req.method === "DELETE") {
        const sid = String(req.headers["mcp-session-id"] || "");
        if (sid && !revokedSessions.has(sid)) {
          mcpSessions.delete(sid);
          setBoundedMap(revokedSessions, sid, Date.now(), 500);
          res.writeHead(200, buildSecurityHeaders(req, {}, corsOrigin));
          res.end();
          return;
        }
        return sendJson(req, res, 404, { error: "session_not_found" }, {}, corsOrigin);
      }

      if (req.method === "GET") {
        res.writeHead(405, buildSecurityHeaders(req, { Allow: "POST, DELETE, OPTIONS" }, corsOrigin));
        res.end();
        return;
      }

      if (req.method === "POST") {
        const raw = await readBody(req);
        let payload;
        try {
          payload = JSON.parse(raw);
        } catch {
          return sendJson(req, res, 400, {
            jsonrpc: "2.0",
            id: null,
            error: { code: -32700, message: "Parse error" },
          });
        }

        const isInitRequest = Array.isArray(payload)
          ? payload.some((m) => m && m.method === "initialize")
          : payload && payload.method === "initialize";

        let sessionId = String(req.headers["mcp-session-id"] || "");
        if (isInitRequest) {
          sessionId = crypto.randomUUID();
          setBoundedMap(mcpSessions, sessionId, { createdAt: Date.now() }, 200);
        } else if (sessionId) {
          if (revokedSessions.has(sessionId)) {
            return sendJson(req, res, 404, {
              jsonrpc: "2.0",
              id: null,
              error: { code: -32001, message: "Session terminated" },
            });
          }
          if (!mcpSessions.has(sessionId)) {
            // 服务重启后允许持有合法持久化 Bearer Token 的客户端无缝续接会话
            setBoundedMap(mcpSessions, sessionId, { createdAt: Date.now() }, 200);
          }
        }

        const extraHeaders = sessionId ? { "Mcp-Session-Id": sessionId } : {};

        if (Array.isArray(payload)) {
          if (payload.length === 0) {
            return sendJson(req, res, 400, {
              jsonrpc: "2.0",
              id: null,
              error: { code: -32600, message: "Empty batch" },
            });
          }
          const responses = (await Promise.all(payload.map((m) => handleJsonRpcMessage(m)))).filter(Boolean);
          if (responses.length === 0) {
            res.writeHead(202, buildSecurityHeaders(req, extraHeaders));
            res.end();
            return;
          }
          return sendJson(req, res, 200, responses, extraHeaders);
        }

        // 若单次调用耗时超过 SSE_UPGRADE_DELAY_MS 且客户端声明支持 text/event-stream，
        // 则自动切换为 Streamable HTTP SSE 流，持续推送进度通知与保活心跳，防止长等待被网关/客户端误判为断连
        const acceptsSse = String(req.headers.accept || "").toLowerCase().includes("text/event-stream");
        let sseActive = false;
        let clientClosed = false;
        let sseKeepaliveTimer = null;

        const writeSseEvent = (dataObj, eventName = "message") => {
          if (!sseActive || clientClosed || res.writableEnded || res.destroyed) return;
          try {
            res.write(`event: ${eventName}\ndata: ${JSON.stringify(dataObj)}\n\n`);
          } catch {}
        };

        const writeSseComment = (comment) => {
          if (!sseActive || clientClosed || res.writableEnded || res.destroyed) return;
          try {
            res.write(`: ${comment}\n\n`);
          } catch {}
        };

        const startSseStream = (reasonText = "working") => {
          if (sseActive || clientClosed || res.headersSent || res.writableEnded || res.destroyed) return;
          sseActive = true;
          res.writeHead(
            200,
            buildSecurityHeaders(
              req,
              {
                ...extraHeaders,
                "Content-Type": "text/event-stream; charset=utf-8",
                "Cache-Control": "no-cache, no-transform",
                Connection: "keep-alive",
                "X-Accel-Buffering": "no",
              },
              corsOrigin
            )
          );
          if (typeof res.flushHeaders === "function") res.flushHeaders();
          writeSseComment(`connected (${reasonText})`);
          const initToken = payload?.params?._meta?.progressToken;
          if (initToken !== undefined && initToken !== null) {
            writeSseEvent({
              jsonrpc: "2.0",
              method: "notifications/progress",
              params: {
                progressToken: initToken,
                progress: 0,
                message: `本地 MCP 服务正在处理 ${payload?.params?.name || payload?.method || "请求"}...`,
              },
            });
          }
          sseKeepaliveTimer = setInterval(() => {
            writeSseComment(`keepalive ${new Date().toISOString()}`);
          }, PROGRESS_REPORT_INTERVAL_MS);
          if (typeof sseKeepaliveTimer.unref === "function") sseKeepaliveTimer.unref();
        };

        let upgradeTimer = null;
        if (acceptsSse && payload?.id !== undefined) {
          upgradeTimer = setTimeout(() => {
            startSseStream("long-running");
          }, SSE_UPGRADE_DELAY_MS);
          if (typeof upgradeTimer.unref === "function") upgradeTimer.unref();
        }

        const onClose = () => {
          clientClosed = true;
          if (upgradeTimer) clearTimeout(upgradeTimer);
          if (sseKeepaliveTimer) clearInterval(sseKeepaliveTimer);
        };
        req.on("close", onClose);
        res.on("close", onClose);

        const response = await handleJsonRpcMessage(payload, {
          emitProgress: ({ progressToken, progress, message }) => {
            if (!acceptsSse) return;
            if (!sseActive) startSseStream("progress");
            if (progressToken !== undefined && progressToken !== null) {
              writeSseEvent({
                jsonrpc: "2.0",
                method: "notifications/progress",
                params: { progressToken, progress, message },
              });
            }
            writeSseEvent({
              jsonrpc: "2.0",
              method: "notifications/message",
              params: { level: "info", logger: "local-fs-mcp", data: message },
            });
          },
        });

        if (upgradeTimer) clearTimeout(upgradeTimer);
        if (sseKeepaliveTimer) clearInterval(sseKeepaliveTimer);
        req.off("close", onClose);
        res.off("close", onClose);

        if (clientClosed || res.writableEnded || res.destroyed) return;

        if (sseActive) {
          if (response) {
            writeSseEvent(response, "message");
          }
          res.end();
          return;
        }

        if (!response) {
          res.writeHead(202, buildSecurityHeaders(req, extraHeaders));
          res.end();
          return;
        }
        return sendJson(req, res, 200, response, extraHeaders);
      }
    }

    return sendJson(req, res, 404, { error: "not_found" });
  } catch (err) {
    console.error("[Server Error]", err);
    return sendJson(req, res, 500, { error: "internal_error" });
  }
});

// ============================================================
// 10. Local-Only Security Console (127.0.0.1:8788, Never Exposed to Funnel)
// ============================================================
const localAdminServer = http.createServer(async (req, res) => {
  try {
    // 物理强制仅接受本机回环连接
    const remote = req.socket.remoteAddress || "";
    if (remote !== "127.0.0.1" && remote !== "::1" && remote !== "::ffff:127.0.0.1") {
      res.writeHead(403);
      res.end("Forbidden");
      return;
    }

    const urlObj = new URL(req.url || "/", `http://127.0.0.1:${CONFIG.adminPort}`);

    if (req.method === "GET" && urlObj.pathname === "/") {
      res.writeHead(200, {
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "no-store",
        "X-Frame-Options": "DENY",
      });
      res.end(buildUnifiedControlHtml({ isLocalAdmin: true }));
      return;
    }

    // 供本机原生输入框悬浮条 (overlay.ps1) 使用的专属长轮询与控制接口
    if (req.method === "GET" && urlObj.pathname === "/api/overlay-wait") {
      const ovTok = String(req.headers["x-overlay-token"] || "");
      if (!safeEqual(ovTok, OVERLAY_SECRET)) {
        res.writeHead(403, { "Content-Type": "application/json; charset=utf-8" });
        res.end(JSON.stringify({ ok: false, error: "Forbidden" }));
        return;
      }
      lastOverlayPollAt = Date.now();
      const clientSeq = Number(urlObj.searchParams.get("seq") || 0);
      if (clientSeq < overlaySeq) {
        res.writeHead(200, {
          "Content-Type": "application/json; charset=utf-8",
          "Cache-Control": "no-store",
        });
        res.end(
          JSON.stringify({
            ok: true,
            seq: overlaySeq,
            event: clientSeq === 0 ? "init" : lastOverlayEvent,
            snapshot: getPanelSnapshot("", false),
          })
        );
        return;
      }

      const waiter = {
        res,
        timer: setTimeout(() => {
          overlayPollWaiters.delete(waiter);
          try {
            res.writeHead(200, {
              "Content-Type": "application/json; charset=utf-8",
              "Cache-Control": "no-store",
            });
            res.end(
              JSON.stringify({
                ok: true,
                seq: overlaySeq,
                event: "heartbeat",
                snapshot: getPanelSnapshot("", false),
              })
            );
          } catch {}
        }, 15_000),
      };
      overlayPollWaiters.add(waiter);
      req.on("close", () => {
        clearTimeout(waiter.timer);
        overlayPollWaiters.delete(waiter);
      });
      return;
    }

    if (req.method === "POST" && urlObj.pathname === "/api/decision") {
      const csrf = String(req.headers["x-admin-csrf"] || "");
      const ovTok = String(req.headers["x-overlay-token"] || "");
      const validAuth =
        (csrf && safeEqual(csrf, LOCAL_ADMIN_CSRF)) ||
        (ovTok && safeEqual(ovTok, OVERLAY_SECRET));
      if (!validAuth) {
        res.writeHead(403, { "Content-Type": "application/json; charset=utf-8" });
        res.end(JSON.stringify({ ok: false, error: "Invalid local auth token" }));
        return;
      }
      const raw = await readBody(req, 32 * 1024);
      const body = raw ? JSON.parse(raw) : {};
      if (body.action === "reset_pin") {
        activePin = generateSecurePin();
        pinFailedAttempts = 0;
        console.log(`[PIN 重置] 已生成新的 6 位授权 PIN: ${activePin}`);
        res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
        res.end(
          JSON.stringify({
            ok: true,
            message: `已刷新一次性 PIN: ${activePin}`,
            snapshot: getPanelSnapshot("", true),
          })
        );
        return;
      }
      if (body.action === "set_workspace") {
        const newDir = switchWorkspaceDir(body.dir);
        res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
        res.end(
          JSON.stringify({
            ok: true,
            message: `已切换默认工作区: ${newDir}`,
            snapshot: getPanelSnapshot("", true),
          })
        );
        return;
      }
      if (body.action === "remove_workspace_history") {
        removeWorkspaceHistory(body.dir);
        res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
        res.end(
          JSON.stringify({
            ok: true,
            message: "已从常用工作区移除",
            snapshot: getPanelSnapshot("", true),
          })
        );
        return;
      }
      if (body.action === "preview_snapshot") {
        const preview = getSnapshotDiffPreview(String(body.snapshot_id || ""));
        res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
        res.end(
          JSON.stringify({
            ok: true,
            preview,
            snapshot: getPanelSnapshot("", true),
          })
        );
        return;
      }
      if (body.action === "undo_snapshot") {
        const reverted = undoSnapshotEntry(String(body.snapshot_id || ""));
        res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
        res.end(
          JSON.stringify({
            ok: true,
            message: `已撤销修改: ${reverted.displayPath}`,
            snapshot: getPanelSnapshot("", true),
          })
        );
        return;
      }
      const outcome = applyUserControlDecision(body);
      outcome.snapshot = getPanelSnapshot("", true);
      res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
      res.end(JSON.stringify(outcome));
      return;
    }

    res.writeHead(404);
    res.end("Not Found");
  } catch (err) {
    res.writeHead(400, { "Content-Type": "application/json; charset=utf-8" });
    res.end(JSON.stringify({ ok: false, error: err.message }));
  }
});

// 定期清理过期会话与授权码，杜绝内存驻留泄漏
setInterval(() => {
  const now = Date.now();
  for (const [k, v] of authCodes.entries()) if (v.expiresAt <= now) authCodes.delete(k);
  for (const [k, v] of authorizeCsrfTokens.entries()) if (v.expiresAt <= now) authorizeCsrfTokens.delete(k);
  for (const [k, v] of accessTokens.entries()) if (v.expiresAt <= now) accessTokens.delete(k);
  for (const [k, v] of refreshTokens.entries()) if (v.expiresAt <= now) refreshTokens.delete(k);
  for (const [k, v] of oneTimeGrants.entries()) if (v.expiresAt <= now) oneTimeGrants.delete(k);
  for (const [k, v] of pendingApprovals.entries()) if (v.expiresAt <= now) pendingApprovals.delete(k);
}, 60_000).unref();

mcpServer.listen(CONFIG.port, CONFIG.host, () => {
  localAdminServer.listen(CONFIG.adminPort, CONFIG.host, () => {
    fs.writeFileSync(OVERLAY_TOKEN_PATH, OVERLAY_SECRET, { mode: 0o600 });
    console.log("============================================================");
    console.log("  🛡️ 本地文件 MCP 服务器 v0.5.0 已启动");
    console.log("============================================================");
    console.log(`  公网固定入口 : ${CONFIG.publicOrigin}/mcp`);
    console.log(`  本地 MCP监听 : http://${CONFIG.host}:${CONFIG.port}/mcp`);
    console.log(`  本机权限面板 : http://${CONFIG.host}:${CONFIG.adminPort}`);
    console.log(`  默认主工作区 : ${WORKSPACE_REAL}`);
    console.log(`  当前权限档位 : ${PERMISSION_MODES[currentPermissionMode].label} (${currentPermissionMode})`);
    console.log(`  一次性授权PIN: ${activePin}`);
    console.log("============================================================");
  });
});
