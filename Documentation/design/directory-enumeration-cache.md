# Directory Enumeration Cache Design

## Problem

When a client does `ls` on a directory, the SMB flow is:

1. `QUERY_DIRECTORY pattern=*` → returns all 36 files with metadata
2. `QUERY_DIRECTORY pattern=Move&Rename` → re-fetches just that file
3. `QUERY_DIRECTORY pattern=About System 7.5` → re-fetches just that file
4. ... (repeats for every file)

Each individual file query opens a **new directory handle** and triggers a fresh AFP call, even though we just fetched all the metadata in step 1.

For 35 files, this means ~70 AFP calls instead of ~2.

## Root Cause

The macOS SMB client translates POSIX operations literally:
- `readdir()` → QUERY_DIRECTORY with pattern=*
- `stat()` on each file → QUERY_DIRECTORY with specific filename pattern

Each `stat()` opens a new handle (different fileId), so we can't attach cached data to the handle.

## Proposed Solution

### Directory-Level File Metadata Cache

```
Cache key: (directoryPath, fileName)
Cache value: {
    metadata: SMBDirectoryEntry,
    fileMtime: Date,           // The file's own mtime (for staleness detection)
    cachedAt: Date
}
TTL: 5 seconds
```

### Flow

1. **On enumerate (pattern=*)**: Cache each file's metadata, keyed by (dirPath, fileName)

2. **On specific file query (pattern=SomeFile)**:
   - Check cache for (dirPath, "SomeFile")
   - If found and within TTL → return cached (no AFP call)
   - If found but TTL expired → fetch fresh, compare file mtime
     - If mtime unchanged → refresh TTL, return cached
     - If mtime changed → update cache, return fresh
   - If not found → fetch from AFP, cache result

3. **On write operations**: Invalidate cache entries for affected files

### Why This Is Safe

- **Short TTL (5 sec)**: Even if remote file changes, staleness window is brief
- **mtime validation**: After TTL expires, we verify file hasn't changed
- **Write invalidation**: Our own writes immediately invalidate relevant cache entries
- **Read-mostly workload**: Classic Mac file sharing is typically read-heavy

### Trade-offs

- If someone modifies a file on the Classic Mac side, client won't see it for up to 5 seconds
- For a single-user retro/dev use case, this is acceptable
- Could make TTL configurable if needed

### Implementation Location

The cache should live in `AFPBackend` since it's AFP-specific. Could be similar to `AppleDoubleHelper` - an actor with TTL-based caching and mtime validation.

### Expected Improvement

Before: ~85 AFP calls for simple `ls` of 35 files
After: ~2 AFP calls (one enumerate + one end-marker) + occasional mtime checks

## Alternative Considered

**Per-handle caching**: Store enumeration results on the open file handle. But this doesn't work because the client opens a NEW handle for each individual file query (fileId 6 for enumerate, fileId 7/8/9/... for individual queries).

## Status

Not yet implemented. Documented for future work.
