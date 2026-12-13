// inbox/maildir.mjs — poll ~/Maildir/new for inbound emails from Paul, verify sender, and deliver to coord.
import { readdirSync, readFileSync, renameSync, mkdirSync, existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { homedir } from "node:os";
import { randomUUID } from "node:crypto";

const HOME = homedir();

export function parseEmail(raw) {
  const s = String(raw || "");
  const delim = s.includes("\r\n\r\n") ? "\r\n\r\n" : "\n\n";
  const delimIdx = s.indexOf(delim);
  const headerPart = delimIdx !== -1 ? s.slice(0, delimIdx) : s;
  const bodyPart = delimIdx !== -1 ? s.slice(delimIdx + delim.length) : "";

  const headers = {};
  const lines = headerPart.split(/\r?\n/);
  let currentKey = null;

  for (const line of lines) {
    if (/^\s+/.test(line) && currentKey) {
      headers[currentKey] += " " + line.trim();
    } else {
      const idx = line.indexOf(":");
      if (idx !== -1) {
        currentKey = line.slice(0, idx).trim().toLowerCase();
        headers[currentKey] = line.slice(idx + 1).trim();
      }
    }
  }

  const fromHeader = headers["from"] || "";
  const match = fromHeader.match(/<([^>]+)>/) || fromHeader.match(/([a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,})/);
  const fromAddr = match ? (match[1] || match[2]).toLowerCase().trim() : "";

  return {
    from: fromAddr,
    fromRaw: fromHeader,
    subject: headers["subject"] || "(no subject)",
    date: headers["date"] || "",
    messageId: headers["message-id"] || "",
    body: bodyPart.trim(),
  };
}

export async function pollMaildir({
  maildirDir = process.env.FLEET_MAILDIR || join(HOME, "Maildir"),
  alertEmail = process.env.FLEET_ALERT_EMAIL || "",
  pendingDir = join(HOME, ".fleet", "spool", "pending"),
  deliver = null,
  log = console.log,
} = {}) {
  const targetEmail = alertEmail.toLowerCase().trim();
  if (!targetEmail) return { processed: 0 };
  const newDir = join(maildirDir, "new");
  const curDir = join(maildirDir, "cur");
  if (!existsSync(newDir)) return { processed: 0 };
  mkdirSync(curDir, { recursive: true });
  mkdirSync(pendingDir, { recursive: true });

  let files = [];
  try {
    files = readdirSync(newDir).filter((f) => !f.startsWith("."));
  } catch {
    return { processed: 0 };
  }

  let count = 0;

  for (const file of files) {
    const src = join(newDir, file);
    if (!existsSync(src)) continue;
    let raw = "";
    try {
      raw = readFileSync(src, "utf8");
    } catch {
      continue;
    }

    const email = parseEmail(raw);
    const destName = file.includes(":2,") ? file.replace(/:2,.*$/, ":2,S") : `${file}:2,S`;
    const dest = join(curDir, destName);

    try {
      renameSync(src, dest);
    } catch (e) {
      if (log) log(`maildir: failed to move ${file} to cur: ${e.message}`);
      continue;
    }

    if (email.from === targetEmail) {
      const msg = {
        id: randomUUID(),
        at: new Date().toISOString(),
        from_vm: process.env.FLEET_OPERATOR || "owner",
        from_lane: "email",
        to: "coord",
        text: `[email from ${email.from}] ${email.subject}\n\n${email.body}`.trim(),
      };
      const pendingFile = `${Date.now()}-${msg.id}.json`;
      writeFileSync(join(pendingDir, pendingFile), JSON.stringify(msg));
      if (log) log(`maildir: accepted email from ${email.from} (${email.subject}) -> coord`);
      if (typeof deliver === "function") {
        try {
          await deliver(pendingFile);
        } catch (e) {
          if (log) log(`maildir: delivery failed for ${pendingFile}: ${e.message}`);
        }
      }
      count++;
    } else {
      if (log) log(`maildir: dropped email from unverified sender '${email.from}' (expected '${targetEmail}')`);
    }
  }

  return { processed: count };
}

export function startMaildirPoller(options = {}) {
  const intervalMs = options.intervalMs || 15000;
  const timer = setInterval(() => {
    pollMaildir(options).catch((err) => {
      if (options.log) options.log(`maildir error: ${err.message}`);
    });
  }, intervalMs);
  timer.unref?.();
  return () => clearInterval(timer);
}
