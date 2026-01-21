/**
 * Minimal SMB2 Server Implementation for Bun
 *
 * This implements a basic SMB2 server that serves a virtual filesystem.
 * It supports: Negotiate, Session Setup (NTLMSSP), Tree Connect, Create,
 * Query Directory, Read, and Close operations.
 */

import { createServer, type Socket } from "net";

// SMB2 Constants
const SMB2_MAGIC = Buffer.from([0xfe, 0x53, 0x4d, 0x42]); // 0xFE 'SMB'
const SMB2_HEADER_SIZE = 64;

// SMB2 Commands
const SMB2_NEGOTIATE = 0x0000;
const SMB2_SESSION_SETUP = 0x0001;
const SMB2_LOGOFF = 0x0002;
const SMB2_TREE_CONNECT = 0x0003;
const SMB2_TREE_DISCONNECT = 0x0004;
const SMB2_CREATE = 0x0005;
const SMB2_CLOSE = 0x0006;
const SMB2_FLUSH = 0x0007;
const SMB2_READ = 0x0008;
const SMB2_WRITE = 0x0009;
const SMB2_LOCK = 0x000a;
const SMB2_IOCTL = 0x000b;
const SMB2_CANCEL = 0x000c;
const SMB2_ECHO = 0x000d;
const SMB2_QUERY_DIRECTORY = 0x000e;
const SMB2_CHANGE_NOTIFY = 0x000f;
const SMB2_QUERY_INFO = 0x0010;
const SMB2_SET_INFO = 0x0011;

// SMB2 Flags
const SMB2_FLAGS_SERVER_TO_REDIR = 0x00000001;

// File attributes
const FILE_ATTRIBUTE_DIRECTORY = 0x00000010;
const FILE_ATTRIBUTE_NORMAL = 0x00000080;

// Virtual filesystem
interface VirtualFile {
  name: string;
  isDirectory: boolean;
  size: number;
  content?: Buffer;
  created: Date;
  modified: Date;
}

interface VirtualDirectory {
  [name: string]: VirtualFile | VirtualDirectory;
}

// Create virtual filesystem
const virtualFS: VirtualDirectory = {
  "Documents": {
    "readme.txt": {
      name: "readme.txt",
      isDirectory: false,
      size: 0,
      content: Buffer.from("Welcome to the SMB2 test server!\nThis is a virtual filesystem.\n"),
      created: new Date(),
      modified: new Date(),
    } as VirtualFile,
    "hello.txt": {
      name: "hello.txt",
      isDirectory: false,
      size: 0,
      content: Buffer.from("Hello, World!\n"),
      created: new Date(),
      modified: new Date(),
    } as VirtualFile,
  },
  "Photos": {},
  "test.txt": {
    name: "test.txt",
    isDirectory: false,
    size: 0,
    content: Buffer.from("This is a test file in the root directory.\n"),
    created: new Date(),
    modified: new Date(),
  } as VirtualFile,
};

// Update file sizes
function updateFileSizes(dir: VirtualDirectory) {
  for (const [name, entry] of Object.entries(dir)) {
    if ("isDirectory" in entry) {
      const file = entry as VirtualFile;
      if (file.content) {
        file.size = file.content.length;
      }
    } else {
      updateFileSizes(entry as VirtualDirectory);
    }
  }
}
updateFileSizes(virtualFS);

// Session state
interface Session {
  sessionId: bigint;
  authenticated: boolean;
  username: string;
  treeConnects: Map<number, string>; // treeId -> share path
  openFiles: Map<bigint, { path: string; isDirectory: boolean }>; // fileId -> path
}

const sessions = new Map<bigint, Session>();
let nextSessionId = 1n;
let nextTreeId = 1;
let nextFileId = 1n;

// NTLMSSP constants
const NTLMSSP_SIGNATURE = Buffer.from("NTLMSSP\0");
const NTLMSSP_NEGOTIATE = 1;
const NTLMSSP_CHALLENGE = 2;
const NTLMSSP_AUTH = 3;

// Server GUID
const serverGuid = Buffer.alloc(16);
for (let i = 0; i < 16; i++) {
  serverGuid[i] = Math.floor(Math.random() * 256);
}

// Parse SMB2 header
function parseSMB2Header(buffer: Buffer) {
  if (buffer.length < SMB2_HEADER_SIZE) {
    return null;
  }
  if (!buffer.subarray(0, 4).equals(SMB2_MAGIC)) {
    return null;
  }

  return {
    structureSize: buffer.readUInt16LE(4),
    creditCharge: buffer.readUInt16LE(6),
    status: buffer.readUInt32LE(8),
    command: buffer.readUInt16LE(12),
    creditRequest: buffer.readUInt16LE(14),
    flags: buffer.readUInt32LE(16),
    nextCommand: buffer.readUInt32LE(20),
    messageId: buffer.readBigUInt64LE(24),
    asyncId: buffer.readBigUInt64LE(32),
    sessionId: buffer.readBigUInt64LE(40),
    signature: buffer.subarray(48, 64),
  };
}

// Build SMB2 header
function buildSMB2Header(
  command: number,
  status: number,
  flags: number,
  messageId: bigint,
  sessionId: bigint,
  treeId: number = 0
): Buffer {
  const header = Buffer.alloc(SMB2_HEADER_SIZE);
  SMB2_MAGIC.copy(header, 0);
  header.writeUInt16LE(64, 4); // StructureSize
  header.writeUInt16LE(1, 6); // CreditCharge
  header.writeUInt32LE(status, 8); // Status
  header.writeUInt16LE(command, 12); // Command
  header.writeUInt16LE(1, 14); // CreditResponse
  header.writeUInt32LE(flags | SMB2_FLAGS_SERVER_TO_REDIR, 16); // Flags
  header.writeUInt32LE(0, 20); // NextCommand
  header.writeBigUInt64LE(messageId, 24); // MessageId
  header.writeUInt32LE(0, 32); // Reserved/ProcessId
  header.writeUInt32LE(treeId, 36); // TreeId
  header.writeBigUInt64LE(sessionId, 40); // SessionId
  // Signature is zeros
  return header;
}

// Handle Negotiate request
function handleNegotiate(requestHeader: ReturnType<typeof parseSMB2Header>, requestBody: Buffer): Buffer {
  console.log("  -> Negotiate request");

  // Build Negotiate response
  const response = Buffer.alloc(65);
  response.writeUInt16LE(65, 0); // StructureSize
  response.writeUInt16LE(0, 2); // SecurityMode
  response.writeUInt16LE(0x0311, 4); // DialectRevision (SMB 3.1.1)
  response.writeUInt16LE(0, 6); // NegotiateContextCount
  serverGuid.copy(response, 8); // ServerGuid
  response.writeUInt32LE(0, 24); // Capabilities
  response.writeUInt32LE(65536, 28); // MaxTransactSize
  response.writeUInt32LE(65536, 32); // MaxReadSize
  response.writeUInt32LE(65536, 36); // MaxWriteSize
  // SystemTime (current time as FILETIME)
  const now = BigInt(Date.now()) * 10000n + 116444736000000000n;
  response.writeBigUInt64LE(now, 40);
  response.writeBigUInt64LE(now, 48); // ServerStartTime
  response.writeUInt16LE(0, 56); // SecurityBufferOffset
  response.writeUInt16LE(0, 58); // SecurityBufferLength
  response.writeUInt32LE(0, 60); // NegotiateContextOffset

  const header = buildSMB2Header(SMB2_NEGOTIATE, 0, 0, requestHeader!.messageId, 0n);
  return Buffer.concat([header, response]);
}

// Handle Session Setup request
function handleSessionSetup(
  requestHeader: ReturnType<typeof parseSMB2Header>,
  requestBody: Buffer
): Buffer {
  console.log("  -> Session Setup request");

  const securityBufferOffset = requestBody.readUInt16LE(12) - SMB2_HEADER_SIZE;
  const securityBufferLength = requestBody.readUInt16LE(14);

  let sessionId = requestHeader!.sessionId;
  let session: Session;

  if (sessionId === 0n) {
    // New session
    sessionId = nextSessionId++;
    session = {
      sessionId,
      authenticated: false,
      username: "guest",
      treeConnects: new Map(),
      openFiles: new Map(),
    };
    sessions.set(sessionId, session);
  } else {
    session = sessions.get(sessionId)!;
  }

  // Check for NTLMSSP
  const securityBuffer = requestBody.subarray(
    securityBufferOffset,
    securityBufferOffset + securityBufferLength
  );

  let responseSecurityBuffer: Buffer;
  let status = 0;

  if (securityBuffer.length > 8 && securityBuffer.subarray(0, 8).equals(NTLMSSP_SIGNATURE)) {
    const messageType = securityBuffer.readUInt32LE(8);

    if (messageType === NTLMSSP_NEGOTIATE) {
      // Send NTLMSSP Challenge
      console.log("    NTLMSSP Negotiate -> Challenge");
      responseSecurityBuffer = buildNTLMSSPChallenge();
      status = 0xc0000016; // STATUS_MORE_PROCESSING_REQUIRED
    } else if (messageType === NTLMSSP_AUTH) {
      // Accept authentication
      console.log("    NTLMSSP Auth -> Accepted");
      session.authenticated = true;
      responseSecurityBuffer = Buffer.alloc(0);
      status = 0; // STATUS_SUCCESS
    } else {
      responseSecurityBuffer = Buffer.alloc(0);
    }
  } else {
    // No valid security buffer, accept anyway for testing
    session.authenticated = true;
    responseSecurityBuffer = Buffer.alloc(0);
  }

  // Build Session Setup response
  const responseBodySize = 9 + responseSecurityBuffer.length;
  const response = Buffer.alloc(responseBodySize);
  response.writeUInt16LE(9, 0); // StructureSize
  response.writeUInt16LE(0, 2); // SessionFlags
  response.writeUInt16LE(SMB2_HEADER_SIZE + 8, 4); // SecurityBufferOffset
  response.writeUInt16LE(responseSecurityBuffer.length, 6); // SecurityBufferLength
  responseSecurityBuffer.copy(response, 8);

  const header = buildSMB2Header(SMB2_SESSION_SETUP, status, 0, requestHeader!.messageId, sessionId);
  return Buffer.concat([header, response]);
}

// Build NTLMSSP Challenge message
function buildNTLMSSPChallenge(): Buffer {
  const targetName = Buffer.from("SERVER", "utf16le");
  const challenge = Buffer.alloc(8);
  for (let i = 0; i < 8; i++) {
    challenge[i] = Math.floor(Math.random() * 256);
  }

  // Fixed size NTLMSSP Challenge
  const msg = Buffer.alloc(56 + targetName.length);

  // Signature
  NTLMSSP_SIGNATURE.copy(msg, 0);
  // Message Type
  msg.writeUInt32LE(NTLMSSP_CHALLENGE, 8);

  // Target Name fields
  msg.writeUInt16LE(targetName.length, 12); // TargetNameLen
  msg.writeUInt16LE(targetName.length, 14); // TargetNameMaxLen
  msg.writeUInt32LE(56, 16); // TargetNameBufferOffset

  // Negotiate Flags
  msg.writeUInt32LE(0xe2898235, 20);

  // Server Challenge
  challenge.copy(msg, 24);

  // Reserved
  msg.writeBigUInt64LE(0n, 32);

  // Target Info fields (empty)
  msg.writeUInt16LE(0, 40);
  msg.writeUInt16LE(0, 42);
  msg.writeUInt32LE(0, 44);

  // Version
  msg.writeUInt8(6, 48); // Major
  msg.writeUInt8(1, 49); // Minor
  msg.writeUInt16LE(7601, 50); // Build
  msg.writeUInt32LE(0x0f, 52); // NTLM Revision

  // Target Name
  targetName.copy(msg, 56);

  return msg;
}

// Handle Tree Connect request
function handleTreeConnect(
  requestHeader: ReturnType<typeof parseSMB2Header>,
  requestBody: Buffer
): Buffer {
  console.log("  -> Tree Connect request");

  const pathOffset = requestBody.readUInt16LE(4) - SMB2_HEADER_SIZE;
  const pathLength = requestBody.readUInt16LE(6);
  const pathBuffer = requestBody.subarray(pathOffset, pathOffset + pathLength);
  const path = pathBuffer.toString("utf16le");

  console.log(`    Path: ${path}`);

  const session = sessions.get(requestHeader!.sessionId);
  if (!session) {
    console.log("    ERROR: No session");
    const header = buildSMB2Header(
      SMB2_TREE_CONNECT,
      0xc0000022,
      0,
      requestHeader!.messageId,
      requestHeader!.sessionId
    );
    return Buffer.concat([header, Buffer.alloc(16)]);
  }

  const treeId = nextTreeId++;
  session.treeConnects.set(treeId, path);

  // Build Tree Connect response
  const response = Buffer.alloc(16);
  response.writeUInt16LE(16, 0); // StructureSize
  response.writeUInt8(0x01, 2); // ShareType: Disk
  response.writeUInt8(0, 3); // Reserved
  response.writeUInt32LE(0x00000030, 4); // ShareFlags
  response.writeUInt32LE(0x001f01ff, 8); // Capabilities
  response.writeUInt32LE(0x001f01ff, 12); // MaximalAccess

  const header = buildSMB2Header(
    SMB2_TREE_CONNECT,
    0,
    0,
    requestHeader!.messageId,
    requestHeader!.sessionId,
    treeId
  );
  return Buffer.concat([header, response]);
}

// Handle Create request (open file/directory)
function handleCreate(
  requestHeader: ReturnType<typeof parseSMB2Header>,
  requestBody: Buffer,
  treeId: number
): Buffer {
  const nameOffset = requestBody.readUInt16LE(44) - SMB2_HEADER_SIZE;
  const nameLength = requestBody.readUInt16LE(46);
  const nameBuffer = requestBody.subarray(nameOffset, nameOffset + nameLength);
  const fileName = nameBuffer.toString("utf16le");

  console.log(`  -> Create request: "${fileName}"`);

  const session = sessions.get(requestHeader!.sessionId);
  if (!session) {
    const header = buildSMB2Header(
      SMB2_CREATE,
      0xc0000022,
      0,
      requestHeader!.messageId,
      requestHeader!.sessionId,
      treeId
    );
    return Buffer.concat([header, Buffer.alloc(89)]);
  }

  // Look up the file/directory in virtual FS
  let entry: VirtualFile | VirtualDirectory | undefined;
  let isDirectory = false;

  if (fileName === "" || fileName === "\\") {
    // Root directory
    entry = virtualFS;
    isDirectory = true;
  } else {
    const parts = fileName.replace(/\\/g, "/").split("/").filter((p) => p);
    let current: VirtualDirectory = virtualFS;

    for (let i = 0; i < parts.length; i++) {
      const part = parts[i];
      const found = Object.entries(current).find(
        ([name]) => name.toLowerCase() === part.toLowerCase()
      );

      if (!found) {
        entry = undefined;
        break;
      }

      const [, value] = found;
      if (i === parts.length - 1) {
        entry = value;
        isDirectory = !("isDirectory" in value) || (value as VirtualFile).isDirectory;
      } else {
        if ("isDirectory" in value && !(value as VirtualFile).isDirectory) {
          entry = undefined;
          break;
        }
        current = value as VirtualDirectory;
      }
    }
  }

  if (!entry) {
    console.log("    -> File not found");
    const header = buildSMB2Header(
      SMB2_CREATE,
      0xc0000034, // STATUS_OBJECT_NAME_NOT_FOUND
      0,
      requestHeader!.messageId,
      requestHeader!.sessionId,
      treeId
    );
    return Buffer.concat([header, Buffer.alloc(89)]);
  }

  // Assign a file ID
  const fileId = nextFileId++;
  session.openFiles.set(fileId, { path: fileName, isDirectory });

  // Build Create response
  const response = Buffer.alloc(89);
  response.writeUInt16LE(89, 0); // StructureSize
  response.writeUInt8(0, 2); // OplockLevel
  response.writeUInt8(0, 3); // Flags

  // CreateAction
  response.writeUInt32LE(1, 4); // FILE_OPENED

  // Times
  const now = BigInt(Date.now()) * 10000n + 116444736000000000n;
  response.writeBigUInt64LE(now, 8); // CreationTime
  response.writeBigUInt64LE(now, 16); // LastAccessTime
  response.writeBigUInt64LE(now, 24); // LastWriteTime
  response.writeBigUInt64LE(now, 32); // ChangeTime

  // AllocationSize and EndOfFile
  if (!isDirectory && "size" in (entry as VirtualFile)) {
    const size = BigInt((entry as VirtualFile).size);
    response.writeBigUInt64LE(size, 40);
    response.writeBigUInt64LE(size, 48);
  }

  // FileAttributes
  response.writeUInt32LE(
    isDirectory ? FILE_ATTRIBUTE_DIRECTORY : FILE_ATTRIBUTE_NORMAL,
    56
  );

  // Reserved2
  response.writeUInt32LE(0, 60);

  // FileId (16 bytes - persistent + volatile)
  response.writeBigUInt64LE(fileId, 64); // Persistent
  response.writeBigUInt64LE(fileId, 72); // Volatile

  // CreateContextsOffset/Length
  response.writeUInt32LE(0, 80);
  response.writeUInt32LE(0, 84);

  const header = buildSMB2Header(
    SMB2_CREATE,
    0,
    0,
    requestHeader!.messageId,
    requestHeader!.sessionId,
    treeId
  );
  return Buffer.concat([header, response]);
}

// Handle Query Directory request
function handleQueryDirectory(
  requestHeader: ReturnType<typeof parseSMB2Header>,
  requestBody: Buffer,
  treeId: number
): Buffer {
  const fileId = requestBody.readBigUInt64LE(8);
  const patternOffset = requestBody.readUInt16LE(24) - SMB2_HEADER_SIZE;
  const patternLength = requestBody.readUInt16LE(26);
  const outputBufferLength = requestBody.readUInt32LE(28);

  let pattern = "*";
  if (patternLength > 0) {
    pattern = requestBody.subarray(patternOffset, patternOffset + patternLength).toString("utf16le");
  }

  console.log(`  -> Query Directory: fileId=${fileId}, pattern="${pattern}"`);

  const session = sessions.get(requestHeader!.sessionId);
  if (!session) {
    const header = buildSMB2Header(
      SMB2_QUERY_DIRECTORY,
      0xc0000022,
      0,
      requestHeader!.messageId,
      requestHeader!.sessionId,
      treeId
    );
    return Buffer.concat([header, Buffer.alloc(9)]);
  }

  const openFile = session.openFiles.get(fileId);
  if (!openFile || !openFile.isDirectory) {
    const header = buildSMB2Header(
      SMB2_QUERY_DIRECTORY,
      0xc0000008, // STATUS_INVALID_HANDLE
      0,
      requestHeader!.messageId,
      requestHeader!.sessionId,
      treeId
    );
    return Buffer.concat([header, Buffer.alloc(9)]);
  }

  // Get directory contents
  let dir: VirtualDirectory = virtualFS;
  if (openFile.path && openFile.path !== "" && openFile.path !== "\\") {
    const parts = openFile.path.replace(/\\/g, "/").split("/").filter((p) => p);
    for (const part of parts) {
      const found = Object.entries(dir).find(
        ([name]) => name.toLowerCase() === part.toLowerCase()
      );
      if (found) {
        dir = found[1] as VirtualDirectory;
      }
    }
  }

  // Build directory listing
  const entries: Buffer[] = [];
  const now = BigInt(Date.now()) * 10000n + 116444736000000000n;

  for (const [name, entry] of Object.entries(dir)) {
    const nameBuffer = Buffer.from(name, "utf16le");
    const isDir = !("isDirectory" in entry) || (entry as VirtualFile).isDirectory !== false;
    const fileSize = isDir ? 0n : BigInt((entry as VirtualFile).size || 0);

    // FILE_BOTH_DIR_INFORMATION structure
    const entrySize = 94 + nameBuffer.length;
    const paddedSize = (entrySize + 7) & ~7; // 8-byte alignment
    const entryBuffer = Buffer.alloc(paddedSize);

    entryBuffer.writeUInt32LE(0, 0); // NextEntryOffset (will be fixed)
    entryBuffer.writeUInt32LE(0, 4); // FileIndex
    entryBuffer.writeBigUInt64LE(now, 8); // CreationTime
    entryBuffer.writeBigUInt64LE(now, 16); // LastAccessTime
    entryBuffer.writeBigUInt64LE(now, 24); // LastWriteTime
    entryBuffer.writeBigUInt64LE(now, 32); // ChangeTime
    entryBuffer.writeBigUInt64LE(fileSize, 40); // EndOfFile
    entryBuffer.writeBigUInt64LE(fileSize, 48); // AllocationSize
    entryBuffer.writeUInt32LE(isDir ? FILE_ATTRIBUTE_DIRECTORY : FILE_ATTRIBUTE_NORMAL, 56);
    entryBuffer.writeUInt32LE(nameBuffer.length, 60); // FileNameLength
    entryBuffer.writeUInt32LE(0, 64); // EaSize
    entryBuffer.writeUInt8(0, 68); // ShortNameLength
    // ShortName[12] at offset 70 (24 bytes)
    nameBuffer.copy(entryBuffer, 94); // FileName

    entries.push(entryBuffer);
  }

  if (entries.length === 0) {
    const header = buildSMB2Header(
      SMB2_QUERY_DIRECTORY,
      0x80000006, // STATUS_NO_MORE_FILES
      0,
      requestHeader!.messageId,
      requestHeader!.sessionId,
      treeId
    );
    return Buffer.concat([header, Buffer.alloc(9)]);
  }

  // Fix NextEntryOffset for all but last entry
  let offset = 0;
  for (let i = 0; i < entries.length - 1; i++) {
    entries[i].writeUInt32LE(entries[i].length, 0);
    offset += entries[i].length;
  }

  const outputBuffer = Buffer.concat(entries);

  // Build response
  const response = Buffer.alloc(9 + outputBuffer.length);
  response.writeUInt16LE(9, 0); // StructureSize
  response.writeUInt16LE(SMB2_HEADER_SIZE + 8, 2); // OutputBufferOffset
  response.writeUInt32LE(outputBuffer.length, 4); // OutputBufferLength
  outputBuffer.copy(response, 8);

  const header = buildSMB2Header(
    SMB2_QUERY_DIRECTORY,
    0,
    0,
    requestHeader!.messageId,
    requestHeader!.sessionId,
    treeId
  );
  return Buffer.concat([header, response]);
}

// Handle Read request
function handleRead(
  requestHeader: ReturnType<typeof parseSMB2Header>,
  requestBody: Buffer,
  treeId: number
): Buffer {
  const length = requestBody.readUInt32LE(4);
  const offset = requestBody.readBigUInt64LE(8);
  const fileId = requestBody.readBigUInt64LE(16);

  console.log(`  -> Read: fileId=${fileId}, offset=${offset}, length=${length}`);

  const session = sessions.get(requestHeader!.sessionId);
  if (!session) {
    const header = buildSMB2Header(
      SMB2_READ,
      0xc0000022,
      0,
      requestHeader!.messageId,
      requestHeader!.sessionId,
      treeId
    );
    return Buffer.concat([header, Buffer.alloc(17)]);
  }

  const openFile = session.openFiles.get(fileId);
  if (!openFile) {
    const header = buildSMB2Header(
      SMB2_READ,
      0xc0000008, // STATUS_INVALID_HANDLE
      0,
      requestHeader!.messageId,
      requestHeader!.sessionId,
      treeId
    );
    return Buffer.concat([header, Buffer.alloc(17)]);
  }

  // Find the file
  let file: VirtualFile | undefined;
  const parts = openFile.path.replace(/\\/g, "/").split("/").filter((p) => p);
  let current: VirtualDirectory = virtualFS;

  for (let i = 0; i < parts.length; i++) {
    const part = parts[i];
    const found = Object.entries(current).find(
      ([name]) => name.toLowerCase() === part.toLowerCase()
    );

    if (!found) break;

    if (i === parts.length - 1) {
      if ("content" in found[1]) {
        file = found[1] as VirtualFile;
      }
    } else {
      current = found[1] as VirtualDirectory;
    }
  }

  if (!file || !file.content) {
    const header = buildSMB2Header(
      SMB2_READ,
      0xc0000010, // STATUS_INVALID_DEVICE_REQUEST
      0,
      requestHeader!.messageId,
      requestHeader!.sessionId,
      treeId
    );
    return Buffer.concat([header, Buffer.alloc(17)]);
  }

  // Read data
  const startOffset = Number(offset);
  const data = file.content.subarray(startOffset, startOffset + length);

  if (data.length === 0) {
    const header = buildSMB2Header(
      SMB2_READ,
      0xc0000011, // STATUS_END_OF_FILE
      0,
      requestHeader!.messageId,
      requestHeader!.sessionId,
      treeId
    );
    return Buffer.concat([header, Buffer.alloc(17)]);
  }

  // Build response
  const response = Buffer.alloc(17 + data.length);
  response.writeUInt16LE(17, 0); // StructureSize
  response.writeUInt8(SMB2_HEADER_SIZE + 16, 2); // DataOffset
  response.writeUInt8(0, 3); // Reserved
  response.writeUInt32LE(data.length, 4); // DataLength
  response.writeUInt32LE(0, 8); // DataRemaining
  response.writeUInt32LE(0, 12); // Reserved2
  data.copy(response, 16);

  const header = buildSMB2Header(
    SMB2_READ,
    0,
    0,
    requestHeader!.messageId,
    requestHeader!.sessionId,
    treeId
  );
  return Buffer.concat([header, response]);
}

// Handle Close request
function handleClose(
  requestHeader: ReturnType<typeof parseSMB2Header>,
  requestBody: Buffer,
  treeId: number
): Buffer {
  const fileId = requestBody.readBigUInt64LE(8);
  console.log(`  -> Close: fileId=${fileId}`);

  const session = sessions.get(requestHeader!.sessionId);
  if (session) {
    session.openFiles.delete(fileId);
  }

  // Build response
  const response = Buffer.alloc(60);
  response.writeUInt16LE(60, 0); // StructureSize
  response.writeUInt16LE(0, 2); // Flags

  const header = buildSMB2Header(
    SMB2_CLOSE,
    0,
    0,
    requestHeader!.messageId,
    requestHeader!.sessionId,
    treeId
  );
  return Buffer.concat([header, response]);
}

// Handle incoming SMB2 message
function handleSMB2Message(data: Buffer): Buffer | null {
  const header = parseSMB2Header(data);
  if (!header) {
    console.log("Invalid SMB2 header");
    return null;
  }

  const body = data.subarray(SMB2_HEADER_SIZE);
  const treeId = data.readUInt32LE(36);

  console.log(`SMB2 Command: 0x${header.command.toString(16).padStart(4, "0")}`);

  switch (header.command) {
    case SMB2_NEGOTIATE:
      return handleNegotiate(header, body);
    case SMB2_SESSION_SETUP:
      return handleSessionSetup(header, body);
    case SMB2_TREE_CONNECT:
      return handleTreeConnect(header, body);
    case SMB2_CREATE:
      return handleCreate(header, body, treeId);
    case SMB2_QUERY_DIRECTORY:
      return handleQueryDirectory(header, body, treeId);
    case SMB2_READ:
      return handleRead(header, body, treeId);
    case SMB2_CLOSE:
      return handleClose(header, body, treeId);
    case SMB2_TREE_DISCONNECT:
      console.log("  -> Tree Disconnect");
      return Buffer.concat([
        buildSMB2Header(SMB2_TREE_DISCONNECT, 0, 0, header.messageId, header.sessionId, treeId),
        Buffer.from([4, 0, 0, 0]), // StructureSize + Reserved
      ]);
    case SMB2_LOGOFF:
      console.log("  -> Logoff");
      sessions.delete(header.sessionId);
      return Buffer.concat([
        buildSMB2Header(SMB2_LOGOFF, 0, 0, header.messageId, header.sessionId),
        Buffer.from([4, 0, 0, 0]), // StructureSize + Reserved
      ]);
    case SMB2_ECHO:
      console.log("  -> Echo");
      return Buffer.concat([
        buildSMB2Header(SMB2_ECHO, 0, 0, header.messageId, header.sessionId),
        Buffer.from([4, 0, 0, 0]), // StructureSize + Reserved
      ]);
    default:
      console.log(`  -> Unknown command: 0x${header.command.toString(16)}`);
      return Buffer.concat([
        buildSMB2Header(header.command, 0xc00000bb, 0, header.messageId, header.sessionId, treeId),
        Buffer.alloc(8),
      ]);
  }
}

// Handle client connection
function handleConnection(socket: Socket) {
  console.log(`Client connected: ${socket.remoteAddress}:${socket.remotePort}`);

  let buffer = Buffer.alloc(0);

  socket.on("data", (data) => {
    buffer = Buffer.concat([buffer, data]);

    while (buffer.length >= 4) {
      // Read NetBIOS session header
      const messageLength = buffer.readUInt32BE(0) & 0x00ffffff;

      if (buffer.length < 4 + messageLength) {
        break; // Wait for more data
      }

      const message = buffer.subarray(4, 4 + messageLength);
      buffer = buffer.subarray(4 + messageLength);

      const response = handleSMB2Message(message);
      if (response) {
        // Add NetBIOS session header
        const header = Buffer.alloc(4);
        header.writeUInt32BE(response.length, 0);
        socket.write(Buffer.concat([header, response]));
      }
    }
  });

  socket.on("close", () => {
    console.log("Client disconnected");
  });

  socket.on("error", (err) => {
    console.error("Socket error:", err.message);
  });
}

// Start the server
const PORT = parseInt(process.env.SMB_PORT || "4450", 10);

const server = createServer(handleConnection);

server.listen(PORT, () => {
  console.log(`SMB2 Server listening on port ${PORT}`);
  console.log("");
  console.log("Virtual filesystem:");
  console.log("  /Documents/");
  console.log("    readme.txt (57 bytes)");
  console.log("    hello.txt (14 bytes)");
  console.log("  /Photos/");
  console.log("  test.txt (44 bytes)");
  console.log("");
  console.log("To connect (on macOS):");
  console.log(`  open smb://guest@127.0.0.1:${PORT}/share`);
  console.log("");
  console.log("Or using smbclient:");
  console.log(`  smbclient -p ${PORT} //127.0.0.1/share -N`);
});
