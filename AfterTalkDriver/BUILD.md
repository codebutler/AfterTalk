# AfterTalk UDP - CodeWarrior Build Instructions

All builds done in **CodeWarrior** on classic Mac OS (System 7.5+).

---

## Part 1: Driver Extension

### Step 0: Create Empty Extension File (ResEdit)

Do this first - CodeWarrior merges into an existing file.

1. Open **ResEdit**
2. File → New
3. Save as `AfterTalk UDP` in the `driver/` folder
4. File → Get Info For "AfterTalk UDP"
   - **Type:** `adev`
   - **Creator:** `RCB2` (borrows AVPN's Finder registration)
   - **Has BNDL:** ON (for icon, if AVPN is installed)
   - **Inited:** OFF
5. Save and close

---

### Project 1: ADEV

1. File → New Project
2. Name: `ADEV.µ`, save in `driver/`
3. Edit → Project Settings:
   - **Project Type:** Code Resource
   - **Resource Type:** `adev`
   - **Resource ID:** `2`
   - **Resource Name:** `AfterTalk UDP`
   - **Merge To File:** `AfterTalk UDP` (the file you created in ResEdit)
4. **68K Processor:**
   - Processor: 68020
5. Project → Add Files:
   - `adev.c`
   - (no libraries needed - pure assembly)
6. Project → Make (Cmd-M)
7. **Verify:** Open `AfterTalk UDP` in ResEdit, confirm `adev` ID 2 exists

---

### Project 2: ATLK

1. File → New Project
2. Name: `ATLK.µ`, save in `driver/`
3. Edit → Project Settings:
   - **Project Type:** Code Resource
   - **Resource Type:** `atlk`
   - **Resource ID:** `2`
   - **Resource Name:** `AfterTalk UDP`
   - **Merge To File:** `AfterTalk UDP` (same file!)
4. **68K Processor:**
   - Processor: 68020
5. Project → Add Files:
   - `atlk.c`
   - `atlk.h`
   - `SharedQueues.h`
   - `driver2.2/driver.c`
   - `driver2.2/driver.h`
   - `InterfaceLib` (needed for Gestalt, Memory Manager, etc.)
   - Optional: define `DEBUG_VLOG` in prefix header for QEMU virtio console logging
6. Project → Make
7. **Verify:** `AfterTalk UDP` now also has `atlk` ID 2

---

### Project 3: DRVR

1. File → New Project
2. Name: `DRVR.µ`, save in `driver/`
3. Edit → Project Settings:
   - **Project Type:** Code Resource
   - **Resource Type:** `DRVR`
   - **Resource ID:** `48`
   - **Resource Name:** `.ATUDP`
   - **Merge To File:** `AfterTalk UDP` (same file!)
4. **68K Processor:**
   - Processor: 68020
5. Project → Add Files:
   - `drvr.c`
   - `atlk.h`
   - `SharedQueues.h`
   - `InterfaceLib` (needed for Gestalt, BlockMoveData, etc.)
6. Project → Make
7. **Verify:** `AfterTalk UDP` now has all three:
   - `adev` ID 2
   - `atlk` ID 2
   - `DRVR` ID 48

---

## Part 2: UDP App

### Step 1: Create Project

1. File → New Project
2. Select **MacOS → C/C++ → 68K → 68K Application**
3. Name: `AfterTalkUDP App.µ`
4. Save in: `app/`

### Step 2: Configure Target

1. Edit → Project Settings (or 68K Target Settings)
2. **68K Target:**
   - Project Type: Application
   - File Name: `AfterTalkUDP`
3. **68K Processor:**
   - Processor: 68020
   - **4-Byte Ints: ON** ← Important for Open Transport!
4. **68K Linker:**
   - File Type: `APPL`
   - Creator: `ATUP`
5. Click OK

### Step 3: Add Sources

1. Project → Add Files:
   - `AfterTalkUDP.c`
   - `SharedQueues.h`

### Step 4: Add Libraries (ORDER MATTERS!)

1. Project → Add Files
2. Navigate to `Metrowerks CodeWarrior:MacOS Support:Libraries:MacOS 68K:`
3. Add in this order:
   ```
   OpenTransport.o
   OpenTransportApp.o
   OpenTptInet.o
   SIOUX.68K.Lib
   MathLib68K (4i_8d).Lib
   InterfaceLib
   ```

### Step 5: Build App

1. Project → Make
2. **Verify:** `AfterTalkUDP` application created
3. Double-click to test launch (shows SIOUX window, prints "Driver not found" - that's OK for now)

---

## Build Order Summary

1. **ResEdit:** Create empty `AfterTalk UDP` file (type `adev`, creator `RCB2`)
2. **ADEV.µ:** Build → merges `adev` ID 2
3. **ATLK.µ:** Build → merges `atlk` ID 2
4. **DRVR.µ:** Build → merges `DRVR` ID 48
5. **App.µ:** Build → creates `AfterTalkUDP` application

---

## Validation Checklist

| Step | Check |
|------|-------|
| Empty file created | ResEdit shows type `adev`, creator `RCB2` |
| ADEV builds | `adev` ID 2 in `AfterTalk UDP` |
| ATLK builds | `atlk` ID 2 in `AfterTalk UDP` |
| DRVR builds | `DRVR` ID 48 in `AfterTalk UDP` |
| Finder recognizes | Shows "system extension" kind, has icon (if AVPN installed) |
| App builds | `AfterTalkUDP` launches, shows SIOUX window |
| App prints | "AfterTalk UDP starting..." |

---

## Installation Test

1. Copy `AfterTalk UDP` to `System Folder:Extensions:`
2. Restart Mac
3. Open **Network** control panel
4. "AfterTalk UDP" should appear in list
5. Select it → Click OK/Switch
6. Run `AfterTalkUDP` app
7. Should print: `Found SharedQueues from driver at 0x...`

---

## File Type/Creator Reference

### Extension File
| Field | Value | Notes |
|-------|-------|-------|
| Type | `adev` | AppleTalk device - Network CP scans for this |
| Creator | `RCB2` | Borrows AVPN's Finder registration |
| Has BNDL | ON | Uses AVPN's icon (if installed) |

Using `RCB2` gives you AVPN's icon and "system extension" kind automatically.
Using your own creator (e.g., `ATUP`) works but shows generic icon.

### App File
| Field | Value |
|-------|-------|
| Type | `APPL` |
| Creator | `ATUP` |

---

## Troubleshooting

### Link errors: num2dec, dec2str
Add `MathLib68K` to project. printf pulls in SANE floating point.

### SIOUX window frozen
Already fixed in code - `SIOUXHandleOneEvent()` is called in main loop.

### "Cannot use CFM68K library"
Wrong SIOUX library. Use `SIOUX.68K.Lib`, not `SIOUX.CFM68K.Lib`.

### App says "Driver not found"
Driver not installed, or not selected in Network control panel.
Select "AfterTalk UDP" in Network CP first, then run app.

### Gestalt error -5551
`gestaltDupSelectorErr` - selector already registered. This is OK (code handles it).

### "Error opening file's resource fork"
File transferred incorrectly (resource fork stripped).
Create new project from scratch, or open file in ResEdit to create empty resource fork.

### Extension doesn't show in Network control panel
- Check file type is `adev` (not `INIT`)
- Check file is in `System Folder:Extensions:`
- Restart Mac

### No icon / generic icon
- Need AVPN installed for `RCB2` icon, OR
- Create your own `BNDL`/`FREF`/`ICN#` resources
