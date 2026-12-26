(*
  AfterTalkTestAgent.applescript
  Stay-open Classic Mac OS AppleScript RPC agent for System 7.6.1, Mac OS 8.1,
  Mac OS 8.6, and Mac OS 9.2.2.

  Installation on each golden VM:
    1. Open this file in Script Editor on the Classic Mac.
    2. Save As Application -> check "Stay Open" and "Never Show Startup Screen".
    3. Place the saved "AfterTalkTestAgent" applet into:
         Macintosh HD:System Folder:Startup Items:
    4. Enable Program Linking in Sharing Setup (7.6.1) or File Sharing (8.1-9.2.2)
       and allow linking for user "testuser".

  Remote invocation from AfterTalk host via `aft-vm-lab exec <vm> <action>`:
    ping        -> Apple Event 'AFTL'/'PING'
    mountVolume -> Apple Event 'AFTL'/'MNTV' (direct: "volume|server|zone|user|pass" or "afp://...")
    fileInfo    -> Apple Event 'AFTL'/'FINF' (direct: "Macintosh HD:AfterTalk Fixtures:...")
    printDoc    -> Apple Event 'AFTL'/'PRNT' (direct: "Macintosh HD:AfterTalk Fixtures:Sample.txt")
    getClock    -> Apple Event 'AFTL'/'CLOK'
    dialARAP    -> Apple Event 'AFTL'/'ARAP' (direct: "connect" or "disconnect")
    fetchURL    -> Apple Event 'AFTL'/'FURL' (direct: "http://...")
*)

property agentVersion : "1.0"

on run
	-- Stay-open idle applet; no startup dialog.
end run

on idle
	return 30
end idle

-- ---------------------------------------------------------------------------
-- Raw Apple Event entrypoints invoked by `aft ppc send ... AfterTalkTestAgent`
-- ---------------------------------------------------------------------------

on «event AFTLPING»
	return my ping()
end «event AFTLPING»

on «event AFTLMNTV» payloadText
	return my mountVolumeFromPayload(payloadText as string)
end «event AFTLMNTV»

on «event AFTLFINF» pathText
	return my fileInfo(pathText as string)
end «event AFTLFINF»

on «event AFTLPRNT» pathText
	return my printDoc(pathText as string)
end «event AFTLPRNT»

on «event AFTLCLOK»
	return my getClock()
end «event AFTLCLOK»

on «event AFTLARAP» modeText
	return my dialARAP(modeText as string)
end «event AFTLARAP»

on «event AFTLFURL» urlText
	return my fetchURL(urlText as string)
end «event AFTLFURL»

-- ---------------------------------------------------------------------------
-- Core handlers (also callable directly from Script Editor for local testing)
-- ---------------------------------------------------------------------------

on ping()
	try
		set sysVer to system attribute "sysv"
		set hostNow to (current date) as string
		return "OK|agent=" & agentVersion & "|sysv=" & (sysVer as string) & "|clock=" & hostNow
	on error errMsg number errNum
		return "ERR|" & (errNum as string) & "|" & errMsg
	end try
end ping

on mountVolume(volSpec, userName, passWord)
	try
		if volSpec starts with "afp://" then
			-- Mac OS 8.5+ URL form
			if userName is "" then
				mount volume volSpec
			else
				mount volume volSpec as user name userName with password passWord
			end if
		else
			-- Classic System 7.6.1 / Mac OS 8.1 AppleTalk form: "Volume|Server|Zone"
			set parts to my splitText(volSpec, "|")
			set volName to item 1 of parts
			set srvName to item 2 of parts
			set zoneName to "*"
			if (count of parts) >= 3 then
				set zoneName to item 3 of parts
			end if
			if userName is "" then
				mount volume volName on server srvName in AppleTalk zone zoneName
			else
				mount volume volName on server srvName in AppleTalk zone zoneName as user name userName with password passWord
			end if
		end if

		tell application "Finder"
			set mountedDisks to name of every disk
		end tell
		return "OK|mounted=" & my joinText(mountedDisks, ",")
	on error errMsg number errNum
		return "ERR|" & (errNum as string) & "|" & errMsg
	end try
end mountVolume

on mountVolumeFromPayload(payloadText)
	-- Accepts "afp://..." or "Volume|Server|Zone|User|Password"
	if payloadText starts with "afp://" then
		return my mountVolume(payloadText, "", "")
	end if
	set parts to my splitText(payloadText, "|")
	set n to count of parts
	if n < 2 then
		return "ERR|-50|Expected 'Volume|Server[|Zone[|User|Password]]' or 'afp://...'"
	end if
	set volName to item 1 of parts
	set srvName to item 2 of parts
	set zoneName to "*"
	set userName to ""
	set passWord to ""
	if n >= 3 then set zoneName to item 3 of parts
	if n >= 4 then set userName to item 4 of parts
	if n >= 5 then set passWord to item 5 of parts
	return my mountVolume(volName & "|" & srvName & "|" & zoneName, userName, passWord)
end mountVolumeFromPayload

on fileInfo(pathText)
	try
		set itemAlias to alias pathText
		set fInfo to info for itemAlias
		set fName to name of fInfo
		set fSize to size of fInfo
		set isFolder to folder of fInfo
		set fType to ""
		set fCreator to ""
		if not isFolder then
			try
				set fType to file type of fInfo
			end try
			try
				set fCreator to file creator of fInfo
			end try
		end if
		return "OK|name=" & fName & "|size=" & (fSize as string) & "|folder=" & (isFolder as string) & "|type=" & fType & "|creator=" & fCreator
	on error errMsg number errNum
		return "ERR|" & (errNum as string) & "|" & errMsg
	end try
end fileInfo

on printDoc(pathText)
	try
		set docAlias to alias pathText
		tell application "SimpleText"
			activate
			print docAlias
		end tell
		return "OK|printed=" & pathText
	on error errMsg number errNum
		return "ERR|" & (errNum as string) & "|" & errMsg
	end try
end printDoc

on getClock()
	try
		set nowDate to current date
		set yr to year of nowDate
		set mo to (month of nowDate) as integer
		set dy to day of nowDate
		set secs to time of nowDate
		set hr to secs div 3600
		set rem to secs mod 3600
		set mn to rem div 60
		set sc to rem mod 60
		return "OK|local=" & (yr as string) & "-" & my pad2(mo) & "-" & my pad2(dy) & "T" & my pad2(hr) & ":" & my pad2(mn) & ":" & my pad2(sc) & "|raw=" & (nowDate as string)
	on error errMsg number errNum
		return "ERR|" & (errNum as string) & "|" & errMsg
	end try
end getClock

on dialARAP(modeText)
	-- Uses Apple Remote Access Scripting Addition / Remote Access app on Mac OS 8.1/8.6/9.2.2
	try
		if modeText is "disconnect" or modeText is "hangup" then
			try
				RA disconnect
			on error
				tell application "Remote Access" to disconnect
			end try
			return "OK|arap=disconnected"
		else
			try
				RA connect
			on error
				tell application "Remote Access" to connect
			end try
			return "OK|arap=connected"
		end if
	on error errMsg number errNum
		return "ERR|" & (errNum as string) & "|" & errMsg
	end try
end dialARAP

on fetchURL(urlText)
	try
		-- Prefer Internet Explorer / Classilla / Netscape if installed
		try
			tell application "Internet Explorer"
				activate
				OpenURL urlText
			end tell
			return "OK|browser=Internet Explorer|url=" & urlText
		on error
			try
				tell application "Classilla"
					activate
					GetURL urlText
				end tell
				return "OK|browser=Classilla|url=" & urlText
			on error
				tell application "Netscape Communicator"
					activate
					OpenURL urlText
				end tell
				return "OK|browser=Netscape|url=" & urlText
			end try
		end try
	on error errMsg number errNum
		return "ERR|" & (errNum as string) & "|" & errMsg
	end try
end fetchURL

-- ---------------------------------------------------------------------------
-- String utility helpers (System 7.6.1 AppleScript 1.1 compatible)
-- ---------------------------------------------------------------------------

on splitText(sourceText, delimChar)
	set oldDelims to AppleScript's text item delimiters
	set AppleScript's text item delimiters to delimChar
	set parts to text items of sourceText
	set AppleScript's text item delimiters to oldDelims
	return parts
end splitText

on joinText(itemList, delimChar)
	set oldDelims to AppleScript's text item delimiters
	set AppleScript's text item delimiters to delimChar
	set outText to itemList as string
	set AppleScript's text item delimiters to oldDelims
	return outText
end joinText

on pad2(n)
	if n < 10 then
		return "0" & (n as string)
	end if
	return n as string
end pad2
