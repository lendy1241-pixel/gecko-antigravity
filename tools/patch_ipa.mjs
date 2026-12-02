#!/usr/bin/env node
import fs from "node:fs";
import path from "node:path";

const ORIGINAL_ID = "com.minh-ton.Reynard";
const INJECT_PATH = "@executable_path/Frameworks/GeckoKiosk.dylib";

function readUIntBE(buf, offset, byteCount) {
  if (byteCount === 1) return buf[offset];
  if (byteCount === 2) return buf.readUInt16BE(offset);
  if (byteCount === 4) return buf.readUInt32BE(offset);
  if (byteCount === 8) {
    const val = buf.readBigUInt64BE(offset);
    if (val > BigInt(Number.MAX_SAFE_INTEGER)) {
      throw new Error(`Integer exceeds MAX_SAFE_INTEGER: ${val}`);
    }
    return Number(val);
  }
  let acc = 0n;
  for (let i = 0; i < byteCount; i++) {
    acc = (acc << 8n) | BigInt(buf[offset + i]);
  }
  return Number(acc);
}

export function parseBinaryPlist(buf) {
  if (buf.length < 40 || buf.subarray(0, 8).toString("ascii") !== "bplist00") {
    throw new Error("Expected binary plist starting with bplist00");
  }
  const trailer = buf.subarray(buf.length - 32);
  const offsetIntSize = trailer[6];
  const objectRefSize = trailer[7];
  const numObjects = Number(trailer.readBigUInt64BE(8));
  const topObject = Number(trailer.readBigUInt64BE(16));
  const offsetTableOffset = Number(trailer.readBigUInt64BE(24));

  const offsets = new Array(numObjects);
  for (let i = 0; i < numObjects; i++) {
    offsets[i] = readUIntBE(buf, offsetTableOffset + i * offsetIntSize, offsetIntSize);
  }

  function readLength(pos, info) {
    if (info !== 0x0f) {
      return { length: info, nextPos: pos };
    }
    const lenMarker = buf[pos];
    if ((lenMarker & 0xf0) !== 0x10) {
      throw new Error(`Invalid extended length marker 0x${lenMarker.toString(16)} at ${pos}`);
    }
    const byteCount = 1 << (lenMarker & 0x0f);
    const length = readUIntBE(buf, pos + 1, byteCount);
    return { length, nextPos: pos + 1 + byteCount };
  }

  function parseObject(objIdx) {
    const offset = offsets[objIdx];
    const marker = buf[offset];
    const type = (marker & 0xf0) >> 4;
    const info = marker & 0x0f;

    switch (type) {
      case 0x0:
        if (info === 0x0 || info === 0x0f) return null;
        if (info === 0x8) return false;
        if (info === 0x9) return true;
        throw new Error(`Unsupported singleton marker 0x${marker.toString(16)}`);

      case 0x1: {
        const byteCount = 1 << info;
        if (byteCount === 8) {
          return { __plistType: "int", value: buf.readBigInt64BE(offset + 1) };
        }
        if (byteCount === 16) {
          let acc = 0n;
          for (let i = 0; i < 16; i++) acc = (acc << 8n) | BigInt(buf[offset + 1 + i]);
          return { __plistType: "int", value: acc };
        }
        return { __plistType: "int", value: BigInt(readUIntBE(buf, offset + 1, byteCount)) };
      }

      case 0x2: {
        const byteCount = 1 << info;
        const val = byteCount === 4 ? buf.readFloatBE(offset + 1) : buf.readDoubleBE(offset + 1);
        return { __plistType: "real", value: val };
      }

      case 0x3: {
        const appleEpochSec = buf.readDoubleBE(offset + 1);
        const unixMs = Math.round((appleEpochSec + 978307200) * 1000);
        return { __plistType: "date", value: new Date(unixMs) };
      }

      case 0x4: {
        const { length, nextPos } = readLength(offset + 1, info);
        return Buffer.from(buf.subarray(nextPos, nextPos + length));
      }

      case 0x5: {
        const { length, nextPos } = readLength(offset + 1, info);
        return buf.subarray(nextPos, nextPos + length).toString("latin1");
      }

      case 0x6: {
        const { length, nextPos } = readLength(offset + 1, info);
        const byteLen = length * 2;
        const copy = Buffer.from(buf.subarray(nextPos, nextPos + byteLen));
        copy.swap16();
        return copy.toString("utf16le");
      }

      case 0x8: {
        const byteCount = info + 1;
        return { __plistType: "uid", value: readUIntBE(buf, offset + 1, byteCount) };
      }

      case 0xa: {
        const { length, nextPos } = readLength(offset + 1, info);
        const arr = new Array(length);
        for (let i = 0; i < length; i++) {
          const ref = readUIntBE(buf, nextPos + i * objectRefSize, objectRefSize);
          arr[i] = parseObject(ref);
        }
        return arr;
      }

      case 0xd: {
        const { length, nextPos } = readLength(offset + 1, info);
        const entries = new Array(length);
        const valTableStart = nextPos + length * objectRefSize;
        for (let i = 0; i < length; i++) {
          const kRef = readUIntBE(buf, nextPos + i * objectRefSize, objectRefSize);
          const vRef = readUIntBE(buf, valTableStart + i * objectRefSize, objectRefSize);
          const key = parseObject(kRef);
          const val = parseObject(vRef);
          entries[i] = [String(key), val];
        }
        return { __plistType: "dict", entries };
      }

      default:
        throw new Error(`Unsupported bplist marker 0x${marker.toString(16)} at offset ${offset}`);
    }
  }

  return parseObject(topObject);
}

function escapeXml(str) {
  return str
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;");
}

function serializeValue(val, indent = "") {
  if (typeof val === "string") {
    return `${indent}<string>${escapeXml(val)}</string>`;
  }
  if (typeof val === "boolean") {
    return `${indent}<${val ? "true" : "false"}/>`;
  }
  if (typeof val === "number") {
    if (Number.isInteger(val)) return `${indent}<integer>${val}</integer>`;
    return `${indent}<real>${val}</real>`;
  }
  if (Buffer.isBuffer(val)) {
    const b64 = val.toString("base64");
    return `${indent}<data>\n${indent}${b64}\n${indent}</data>`;
  }
  if (Array.isArray(val)) {
    if (val.length === 0) return `${indent}<array/>`;
    const inner = val.map((item) => serializeValue(item, indent + "\t")).join("\n");
    return `${indent}<array>\n${inner}\n${indent}</array>`;
  }
  if (val && typeof val === "object") {
    if (val.__plistType === "int") {
      return `${indent}<integer>${val.value.toString()}</integer>`;
    }
    if (val.__plistType === "real") {
      return `${indent}<real>${val.value}</real>`;
    }
    if (val.__plistType === "date") {
      return `${indent}<date>${val.value.toISOString().replace(/\.\d{3}Z$/, "Z")}</date>`;
    }
    if (val.__plistType === "uid") {
      return `${indent}<dict>\n${indent}\t<key>CF$UID</key>\n${indent}\t<integer>${val.value}</integer>\n${indent}</dict>`;
    }
    const entries = val.__plistType === "dict" ? val.entries : Object.entries(val);
    if (entries.length === 0) return `${indent}<dict/>`;
    const lines = [`${indent}<dict>`];
    for (const [k, v] of entries) {
      lines.push(`${indent}\t<key>${escapeXml(String(k))}</key>`);
      lines.push(serializeValue(v, indent + "\t"));
    }
    lines.push(`${indent}</dict>`);
    return lines.join("\n");
  }
  throw new Error(`Cannot serialize plist value: ${String(val)}`);
}

export function serializeXmlPlist(root) {
  return Buffer.from(
    [
      '<?xml version="1.0" encoding="UTF-8"?>',
      '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
      '<plist version="1.0">',
      serializeValue(root, ""),
      "</plist>",
      "",
    ].join("\n"),
    "utf8"
  );
}

function dictGet(dictNode, key) {
  if (!dictNode || dictNode.__plistType !== "dict") return undefined;
  const found = dictNode.entries.find(([k]) => k === key);
  return found ? found[1] : undefined;
}

function dictSet(dictNode, key, value) {
  const idx = dictNode.entries.findIndex(([k]) => k === key);
  if (idx >= 0) {
    dictNode.entries[idx][1] = value;
  } else {
    dictNode.entries.push([key, value]);
  }
}

function dictDelete(dictNode, key) {
  dictNode.entries = dictNode.entries.filter(([k]) => k !== key);
}

function rewriteStrings(node, fromId, toId) {
  if (typeof node === "string") return node.replaceAll(fromId, toId);
  if (Array.isArray(node)) return node.map((item) => rewriteStrings(item, fromId, toId));
  if (node && typeof node === "object" && node.__plistType === "dict") {
    return {
      __plistType: "dict",
      entries: node.entries.map(([k, v]) => [k, rewriteStrings(v, fromId, toId)]),
    };
  }
  return node;
}

export function patchInfoPlist(rawBuf, bundleId, appName) {
  const parsed = rewriteStrings(parseBinaryPlist(rawBuf), ORIGINAL_ID, bundleId);
  if (dictGet(parsed, "CFBundlePackageType") === "APPL") {
    const cleanName = appName.slice(0, 30);
    dictSet(parsed, "CFBundleDisplayName", cleanName);
    dictSet(parsed, "CFBundleName", cleanName);
    dictDelete(parsed, "CFBundleIconName");
    dictSet(parsed, "CFBundleIcons", {
      CFBundlePrimaryIcon: {
        CFBundleIconFiles: ["AntigravityIcon60x60"],
        CFBundleIconName: "AntigravityIcon",
      },
    });
    dictSet(parsed, "CFBundleIcons~ipad", {
      CFBundlePrimaryIcon: {
        CFBundleIconFiles: ["AntigravityIcon60x60", "AntigravityIcon76x76"],
        CFBundleIconName: "AntigravityIcon",
      },
    });
    const schemeSuffix = bundleId.toLowerCase().replace(/[^a-z0-9]/g, "").slice(-6) || "kiosk1";
    dictSet(parsed, "CFBundleURLTypes", [
      { CFBundleURLName: bundleId, CFBundleURLSchemes: ["gek-" + schemeSuffix] },
    ]);
    dictSet(parsed, "UIStatusBarHidden", true);
    dictSet(parsed, "UIViewControllerBasedStatusBarAppearance", true);
    dictSet(parsed, "UIRequiresFullScreen", true);
    dictSet(parsed, "UIApplicationShortcutItems", [
      {
        UIApplicationShortcutItemType: "com.551uk.gecko.website",
        UIApplicationShortcutItemTitle: "Change Website",
        UIApplicationShortcutItemIconType: "UIApplicationShortcutIconTypeCompose",
      },
      {
        UIApplicationShortcutItemType: "com.551uk.gecko.fresh",
        UIApplicationShortcutItemTitle: "Start New Session",
        UIApplicationShortcutItemIconType: "UIApplicationShortcutIconTypeShuffle",
      },
    ]);
  }
  return serializeXmlPlist(parsed);
}

export function replaceBytesInPlace(buf, fromStr, toStr) {
  const fromBuf = Buffer.from(fromStr, "ascii");
  const toBuf = Buffer.from(toStr, "ascii");
  if (fromBuf.length !== toBuf.length) {
    throw new Error(`Bundle ID length mismatch: ${fromStr.length} != ${toStr.length}`);
  }
  const out = Buffer.from(buf);
  let pos = 0;
  let count = 0;
  while (true) {
    const idx = out.indexOf(fromBuf, pos);
    if (idx === -1) break;
    toBuf.copy(out, idx);
    pos = idx + fromBuf.length;
    count++;
  }
  return { buffer: out, count };
}

export function injectLoadCommand(buf, dylibPath = INJECT_PATH) {
  const out = Buffer.from(buf);
  if (out.length < 32 || out.readUInt32LE(0) !== 0xfeedfacf) {
    throw new Error("Expected a 64-bit ARM Mach-O executable");
  }
  const count = out.readUInt32LE(16);
  const used = out.readUInt32LE(20);
  let pos = 32;
  let firstSection = out.length;

  for (let i = 0; i < count; i++) {
    const cmd = out.readUInt32LE(pos);
    const size = out.readUInt32LE(pos + 4);
    if (cmd === 0x19) {
      const nsects = out.readUInt32LE(pos + 64);
      for (let j = 0; j < nsects; j++) {
        const secOff = out.readUInt32LE(pos + 72 + 80 * j + 48);
        if (secOff > 0 && secOff < firstSection) {
          firstSection = secOff;
        }
      }
    }
    if (cmd === 0xc || cmd === 0xd || cmd === 0x18 || cmd === 0x1f) {
      const strOff = out.readUInt32LE(pos + 8);
      const rawName = out.subarray(pos + strOff, pos + size);
      const nul = rawName.indexOf(0);
      const name = (nul >= 0 ? rawName.subarray(0, nul) : rawName).toString("utf8");
      if (name === dylibPath) {
        return out;
      }
    }
    pos += size;
  }

  if (pos !== 32 + used) {
    throw new Error(`Malformed Mach-O load commands: pos=${pos}, expected=${32 + used}`);
  }
  const nameBytes = Buffer.from(dylibPath + "\0", "utf8");
  const commandSize = (24 + nameBytes.length + 7) & ~7;
  if (pos + commandSize > firstSection) {
    throw new Error(`Insufficient Mach-O header padding (${firstSection - pos} < ${commandSize})`);
  }
  out.fill(0, pos, pos + commandSize);
  out.writeUInt32LE(0xc, pos); // LC_LOAD_DYLIB
  out.writeUInt32LE(commandSize, pos + 4);
  out.writeUInt32LE(24, pos + 8); // str offset
  out.writeUInt32LE(0, pos + 12); // timestamp
  out.writeUInt32LE(0, pos + 16); // current_version
  out.writeUInt32LE(0, pos + 20); // compatibility_version
  nameBytes.copy(out, pos + 24);

  out.writeUInt32LE(count + 1, 16);
  out.writeUInt32LE(used + commandSize, 20);
  if (out.length !== buf.length) {
    throw new Error("Mach-O byte size changed unexpectedly");
  }
  return out;
}

export function locateZipCentralDirectory(fd, fileSize) {
  const tailLen = Math.min(fileSize, 65560);
  const tailOffset = fileSize - tailLen;
  const tail = Buffer.alloc(tailLen);
  fs.readSync(fd, tail, 0, tailLen, tailOffset);

  let eocdLocal = -1;
  for (let i = tailLen - 22; i >= 0; i--) {
    if (tail.readUInt32LE(i) === 0x06054b50) {
      const commentLen = tail.readUInt16LE(i + 20);
      if (tailOffset + i + 22 + commentLen === fileSize) {
        eocdLocal = i;
        break;
      }
    }
  }
  if (eocdLocal === -1) {
    throw new Error("Could not find ZIP End of Central Directory");
  }

  let totalEntries = tail.readUInt16LE(eocdLocal + 10);
  let cdSize = tail.readUInt32LE(eocdLocal + 12);
  let cdOffset = tail.readUInt32LE(eocdLocal + 16);

  if (totalEntries === 0xffff || cdSize === 0xffffffff || cdOffset === 0xffffffff) {
    if (eocdLocal < 20 || tail.readUInt32LE(eocdLocal - 20) !== 0x07064b50) {
      throw new Error("Zip64 EOCD locator missing");
    }
    const zip64Off = Number(tail.readBigUInt64LE(eocdLocal - 12));
    const z64 = Buffer.alloc(56);
    fs.readSync(fd, z64, 0, 56, zip64Off);
    if (z64.readUInt32LE(0) !== 0x06064b50) {
      throw new Error("Invalid Zip64 EOCD signature");
    }
    totalEntries = Number(z64.readBigUInt64LE(32));
    cdSize = Number(z64.readBigUInt64LE(40));
    cdOffset = Number(z64.readBigUInt64LE(48));
  }
  return { totalEntries, cdSize, cdOffset };
}

export function fixZipUnixAttributes(zipPath, attrMap) {
  const stat = fs.statSync(zipPath);
  const fd = fs.openSync(zipPath, "r+");
  try {
    const { totalEntries, cdSize, cdOffset } = locateZipCentralDirectory(fd, stat.size);
    const cdBuf = Buffer.alloc(cdSize);
    fs.readSync(fd, cdBuf, 0, cdSize, cdOffset);

    let pos = 0;
    let count = 0;
    while (pos < cdSize) {
      const sig = cdBuf.readUInt32LE(pos);
      if (sig !== 0x02014b50) {
        throw new Error(`Unexpected Central Directory signature 0x${sig.toString(16)} at ${pos}`);
      }
      const nameLen = cdBuf.readUInt16LE(pos + 28);
      const extraLen = cdBuf.readUInt16LE(pos + 30);
      const commentLen = cdBuf.readUInt16LE(pos + 32);
      const name = cdBuf.subarray(pos + 46, pos + 46 + nameLen).toString("utf8");

      cdBuf.writeUInt16LE(0x0314, pos + 4); // Host OS = Unix (3), version = 20 (2.0)

      let extAttr;
      if (Object.prototype.hasOwnProperty.call(attrMap, name)) {
        extAttr = attrMap[name] >>> 0;
      } else if (name.endsWith("/")) {
        extAttr = (0o040755 << 16) >>> 0;
      } else if (name.endsWith(".dylib")) {
        extAttr = (0o100755 << 16) >>> 0;
      } else {
        extAttr = (0o100644 << 16) >>> 0;
      }
      cdBuf.writeUInt32LE(extAttr, pos + 38);

      pos += 46 + nameLen + extraLen + commentLen;
      count++;
    }
    if (count !== totalEntries) {
      throw new Error(`Central Directory count mismatch: walked ${count}, expected ${totalEntries}`);
    }
    fs.writeSync(fd, cdBuf, 0, cdSize, cdOffset);
    return count;
  } finally {
    fs.closeSync(fd);
  }
}

function parseCliArgs(argv) {
  const args = { _: [] };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a.startsWith("--")) {
      const key = a.slice(2);
      const val = argv[i + 1];
      args[key] = val;
      i++;
    } else {
      args._.push(a);
    }
  }
  return args;
}

if (import.meta.url === `file:///${process.argv[1].replaceAll("\\", "/")}` || path.basename(process.argv[1]) === "patch_ipa.mjs") {
  const cmd = process.argv[2];
  const args = parseCliArgs(process.argv.slice(3));

  if (cmd === "patch-plist") {
    const raw = fs.readFileSync(args.in);
    const out = patchInfoPlist(raw, args["bundle-id"], args.name);
    fs.writeFileSync(args.out, out);
  } else if (cmd === "patch-macho") {
    const raw = fs.readFileSync(args.in);
    const { buffer } = replaceBytesInPlace(raw, ORIGINAL_ID, args["bundle-id"]);
    const out = args.inject === "true" ? injectLoadCommand(buffer) : buffer;
    fs.writeFileSync(args.out, out);
  } else if (cmd === "fix-zip") {
    const attrMap = JSON.parse(fs.readFileSync(args.attrs, "utf8"));
    const count = fixZipUnixAttributes(args.zip, attrMap);
    console.log(`Fixed Unix Central Directory attributes for ${count} ZIP entries`);
  } else if (cmd === "inspect-plist") {
    const raw = fs.readFileSync(args.in);
    const parsed = parseBinaryPlist(raw);
    process.stdout.write(serializeXmlPlist(parsed));
  } else {
    console.error("Usage: patch_ipa.mjs <patch-plist|patch-macho|fix-zip|inspect-plist> ...");
    process.exit(1);
  }
}
