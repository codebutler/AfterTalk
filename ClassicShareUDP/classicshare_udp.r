#include "Types.r"
#include "Dialogs.r"
#include "Controls.r"
#include "Finder.r"
#include "Icons.r"
#include "Retro68.r"

type 'adev' {
    RETRO68_CODE_TYPE
};

type 'atlk' {
    RETRO68_CODE_TYPE
};

type 'DRVR' {
    RETRO68_CODE_TYPE
};

resource 'adev' (172, "adev", locked) {
    dontBreakAtEntry, $$read(ADEV_FLT)
};

resource 'atlk' (172, "atlk", locked, sysHeap) {
    dontBreakAtEntry, $$read(ATLK_FLT)
};

/* DRVR disabled - format causes crash when control panel scans resources
resource 'DRVR' (128, ".CSUDP", locked, sysHeap) {
    dontBreakAtEntry, $$read(DRVR_FLT)
};
*/

resource 'STR ' (131, "servername") {
    "255.255.255.255"
};

resource 'STR ' (129, "Username") {
    "user"
};

resource 'STR ' (130, "Password") {
    "pass"
};

resource 'STR ' (-4032, "ADEV Name") {
    "ClassicShare UDP"
};

data 'icl8' (-4032, preload) {
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FF00 0000 0000 0000 0000 0000 0000 0000"            /* �............... */
	$"0000 0000 0000 0000 0000 0000 0000 00FF"            /* ...............� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF FFFF"            /* �.�������������� */
	$"FFFF FFFF F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 FF2B 2B2B"            /* �.�����������+++ */
	$"2B2B 2B2B FFF6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ++++������������ */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 FF2B FCFC"            /* �.�����������+�� */
	$"FCFC FC2B FFF6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���+������������ */
	$"FF00 F6F6 F6F6 F6F6 F6FA FA00 FF2B FC2A"            /* �.���������.�+�* */
	$"2A2A 002B FFF6 FAFA F6F6 F6F6 F6F6 F6FF"            /* **.+������������ */
	$"FF00 F6F6 F6F6 F6F6 FA00 00FA FF2B FC2A"            /* �.�������..��+�* */
	$"2A2A 002B FFFA F800 FAF6 F6F6 F6F6 F6FF"            /* **.+���.�������� */
	$"FF00 F6F6 F6F6 F6FA 0000 0000 FF2B FA00"            /* �.������....�+�. */
	$"0000 002B FF00 00F8 00FA F6F6 F6F6 F6FF"            /* ...+�..�.������� */
	$"FF00 F6F6 F6F6 F6FA 0000 0000 FF2B 2B2B"            /* �.������....�+++ */
	$"2B2B 2B2B FF00 F800 F8FA F6F6 F6F6 F6FF"            /* ++++�.�.�������� */
	$"FF00 F6F6 F6F6 F6FA F800 0000 FF2B D82B"            /* �.�������...�+�+ */
	$"2BFF FF2B FF00 00F8 00FA F6F6 F6F6 F6FF"            /* +��+�..�.������� */
	$"FF00 F6F6 F6FA FAF8 0000 0000 FF2B F62B"            /* �.������....�+�+ */
	$"2BF6 F62B FF00 F800 F800 FAFA F6F6 F6FF"            /* +��+�.�.�.������ */
	$"FF00 F6F6 FA00 F800 F800 0000 00FF FAFA"            /* �.���.�.�....��� */
	$"FAFA FAFF F600 00F8 00F8 00FA FAF6 F6FF"            /* �����..�.�.����� */
	$"FF00 F6FA 00F8 00F8 0000 0000 00FF FFFF"            /* �.��.�.�.....��� */
	$"FFFF FFFF F600 0000 F800 F800 FAFA F6FF"            /* �����...�.�.���� */
	$"FF00 F6FA F800 F800 0000 0000 0000 F6F6"            /* �.���.�.......�� */
	$"F6F6 F6F6 F600 0000 00F8 00F8 00FA F6FF"            /* �����....�.�.��� */
	$"FF00 F6FA 00F8 00F8 0000 0000 0000 0000"            /* �.��.�.�........ */
	$"0000 0000 0000 F800 F800 F800 F8FA F6FF"            /* ......�.�.�.���� */
	$"FF00 F6F6 FA00 F800 F800 F800 0000 00F8"            /* �.���.�.�.�....� */
	$"00F8 00F8 00F8 00F8 00F8 00F8 00FA F6FF"            /* .�.�.�.�.�.�.��� */
	$"FF00 F6F6 F6FA FAF8 00F8 00FA 0000 0000"            /* �.������.�.�.... */
	$"FAFA FA00 F800 F8FA F800 F800 FAF6 F6FF"            /* ���.�.���.�.���� */
	$"FF00 F6F6 F6F6 F6FA FAFA FAF6 FAFA FAFA"            /* �.�������������� */
	$"F6F6 F6FA FAFA FAF6 FAFA FAFA F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'icl8' (128) {
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FF00 0000 0000 0000 0000 0000 0000 0000"            /* �............... */
	$"0000 0000 0000 0000 0000 0000 0000 00FF"            /* ...............� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF FFFF"            /* �.�������������� */
	$"FFFF FFFF F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 FF2B 2B2B"            /* �.�����������+++ */
	$"2B2B 2B2B FFF6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ++++������������ */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 FF2B FCFC"            /* �.�����������+�� */
	$"FCFC FC2B FFF6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���+������������ */
	$"FF00 F6F6 F6F6 F6F6 F6FA FA00 FF2B FC2A"            /* �.���������.�+�* */
	$"2A2A 002B FFF6 FAFA F6F6 F6F6 F6F6 F6FF"            /* **.+������������ */
	$"FF00 F6F6 F6F6 F6F6 FA00 00FA FF2B FC2A"            /* �.�������..��+�* */
	$"2A2A 002B FFFA F800 FAF6 F6F6 F6F6 F6FF"            /* **.+���.�������� */
	$"FF00 F6F6 F6F6 F6FA 0000 0000 FF2B FA00"            /* �.������....�+�. */
	$"0000 002B FF00 00F8 00FA F6F6 F6F6 F6FF"            /* ...+�..�.������� */
	$"FF00 F6F6 F6F6 F6FA 0000 0000 FF2B 2B2B"            /* �.������....�+++ */
	$"2B2B 2B2B FF00 F800 F8FA F6F6 F6F6 F6FF"            /* ++++�.�.�������� */
	$"FF00 F6F6 F6F6 F6FA F800 0000 FF2B D82B"            /* �.�������...�+�+ */
	$"2BFF FF2B FF00 00F8 00FA F6F6 F6F6 F6FF"            /* +��+�..�.������� */
	$"FF00 F6F6 F6FA FAF8 0000 0000 FF2B F62B"            /* �.������....�+�+ */
	$"2BF6 F62B FF00 F800 F800 FAFA F6F6 F6FF"            /* +��+�.�.�.������ */
	$"FF00 F6F6 FA00 F800 F800 0000 00FF FAFA"            /* �.���.�.�....��� */
	$"FAFA FAFF F600 00F8 00F8 00FA FAF6 F6FF"            /* �����..�.�.����� */
	$"FF00 F6FA 00F8 00F8 0000 0000 00FF FFFF"            /* �.��.�.�.....��� */
	$"FFFF FFFF F600 0000 F800 F800 FAFA F6FF"            /* �����...�.�.���� */
	$"FF00 F6FA F800 F800 0000 0000 0000 F6F6"            /* �.���.�.......�� */
	$"F6F6 F6F6 F600 0000 00F8 00F8 00FA F6FF"            /* �����....�.�.��� */
	$"FF00 F6FA 00F8 00F8 0000 0000 0000 0000"            /* �.��.�.�........ */
	$"0000 0000 0000 F800 F800 F800 F8FA F6FF"            /* ......�.�.�.���� */
	$"FF00 F6F6 FA00 F800 F800 F800 0000 00F8"            /* �.���.�.�.�....� */
	$"00F8 00F8 00F8 00F8 00F8 00F8 00FA F6FF"            /* .�.�.�.�.�.�.��� */
	$"FF00 F6F6 F6FA FAF8 00F8 00FA 0000 0000"            /* �.������.�.�.... */
	$"FAFA FA00 F800 F8FA F800 F800 FAF6 F6FF"            /* ���.�.���.�.���� */
	$"FF00 F6F6 F6F6 F6FA FAFA FAF6 FAFA FAFA"            /* �.�������������� */
	$"F6F6 F6FA FAFA FAF6 FAFA FAFA F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'icl8' (-16455) {
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FF00 0000 0000 0000 0000 0000 0000 0000"            /* �............... */
	$"0000 0000 0000 0000 0000 0000 0000 00FF"            /* ...............� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF FFFF"            /* �.�������������� */
	$"FFFF FFFF F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 FF2B 2B2B"            /* �.�����������+++ */
	$"2B2B 2B2B FFF6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ++++������������ */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 FF2B FCFC"            /* �.�����������+�� */
	$"FCFC FC2B FFF6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���+������������ */
	$"FF00 F6F6 F6F6 F6F6 F6FA FA00 FF2B FC2A"            /* �.���������.�+�* */
	$"2A2A 002B FFF6 FAFA F6F6 F6F6 F6F6 F6FF"            /* **.+������������ */
	$"FF00 F6F6 F6F6 F6F6 FA00 00FA FF2B FC2A"            /* �.�������..��+�* */
	$"2A2A 002B FFFA F800 FAF6 F6F6 F6F6 F6FF"            /* **.+���.�������� */
	$"FF00 F6F6 F6F6 F6FA 0000 0000 FF2B FA00"            /* �.������....�+�. */
	$"0000 002B FF00 00F8 00FA F6F6 F6F6 F6FF"            /* ...+�..�.������� */
	$"FF00 F6F6 F6F6 F6FA 0000 0000 FF2B 2B2B"            /* �.������....�+++ */
	$"2B2B 2B2B FF00 F800 F8FA F6F6 F6F6 F6FF"            /* ++++�.�.�������� */
	$"FF00 F6F6 F6F6 F6FA F800 0000 FF2B D82B"            /* �.�������...�+�+ */
	$"2BFF FF2B FF00 00F8 00FA F6F6 F6F6 F6FF"            /* +��+�..�.������� */
	$"FF00 F6F6 F6FA FAF8 0000 0000 FF2B F62B"            /* �.������....�+�+ */
	$"2BF6 F62B FF00 F800 F800 FAFA F6F6 F6FF"            /* +��+�.�.�.������ */
	$"FF00 F6F6 FA00 F800 F800 0000 00FF FAFA"            /* �.���.�.�....��� */
	$"FAFA FAFF F600 00F8 00F8 00FA FAF6 F6FF"            /* �����..�.�.����� */
	$"FF00 F6FA 00F8 00F8 0000 0000 00FF FFFF"            /* �.��.�.�.....��� */
	$"FFFF FFFF F600 0000 F800 F800 FAFA F6FF"            /* �����...�.�.���� */
	$"FF00 F6FA F800 F800 0000 0000 0000 F6F6"            /* �.���.�.......�� */
	$"F6F6 F6F6 F600 0000 00F8 00F8 00FA F6FF"            /* �����....�.�.��� */
	$"FF00 F6FA 00F8 00F8 0000 0000 0000 0000"            /* �.��.�.�........ */
	$"0000 0000 0000 F800 F800 F800 F8FA F6FF"            /* ......�.�.�.���� */
	$"FF00 F6F6 FA00 F800 F800 F800 0000 00F8"            /* �.���.�.�.�....� */
	$"00F8 00F8 00F8 00F8 00F8 00F8 00FA F6FF"            /* .�.�.�.�.�.�.��� */
	$"FF00 F6F6 F6FA FAF8 00F8 00FA 0000 0000"            /* �.������.�.�.... */
	$"FAFA FA00 F800 F8FA F800 F800 FAF6 F6FF"            /* ���.�.���.�.���� */
	$"FF00 F6F6 F6F6 F6FA FAFA FAF6 FAFA FAFA"            /* �.�������������� */
	$"F6F6 F6FA FAFA FAF6 FAFA FAFA F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FF00 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6"            /* �.�������������� */
	$"F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'icl4' (-4032, preload) {
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"F000 0000 0000 0000 0000 0000 0000 000F"            /* �............... */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CFFF FFFF CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC FCCC CCCC FCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC FCEE EEEC FCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CDD0 FCEC CC0C FCDD CCCC CCCF"            /* ���������.������ */
	$"F0CC CCCC D00D FCEC CC0C FDC0 DCCC CCCF"            /* �����.���.������ */
	$"F0CC CCCD 0000 FCD0 000C F00C 0DCC CCCF"            /* ����..��..�..��� */
	$"F0CC CCCD 0000 FCCC CCCC F0C0 CDCC CCCF"            /* ����..���������� */
	$"F0CC CCCD C000 FC3C CFFC F00C 0DCC CCCF"            /* �����.�<���..��� */
	$"F0CC CDDC 0000 FCCC CCCC F0C0 C0DD CCCF"            /* ����..���������� */
	$"F0CC D0C0 C000 0FDD DDDF C00C 0C0D DCCF"            /* �����..����...�� */
	$"F0CD 0C0C 0000 0FFF FFFF C000 C0C0 DDCF"            /* ��.....����.���� */
	$"F0CD C0C0 0000 00CC CCCC C000 0C0C 0DCF"            /* ����...����....� */
	$"F0CD 0C0C 0000 0000 0000 00C0 C0C0 CDCF"            /* ��.........����� */
	$"F0CC D0C0 C0C0 000C 0C0C 0C0C 0C0C 0DCF"            /* ������.........� */
	$"F0CC CDDC 0C0D 0000 DDD0 C0CD C0C0 DCCF"            /* ����....�������� */
	$"F0CC CCCD DDDC DDDD CCCD DDDC DDDD CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'icl4' (128) {
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"F000 0000 0000 0000 0000 0000 0000 000F"            /* �............... */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CFFF FFFF CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC FCCC CCCC FCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC FCEE EEEC FCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CDD0 FCEC CC0C FCDD CCCC CCCF"            /* ���������.������ */
	$"F0CC CCCC D00D FCEC CC0C FDC0 DCCC CCCF"            /* �����.���.������ */
	$"F0CC CCCD 0000 FCD0 000C F00C 0DCC CCCF"            /* ����..��..�..��� */
	$"F0CC CCCD 0000 FCCC CCCC F0C0 CDCC CCCF"            /* ����..���������� */
	$"F0CC CCCD C000 FC3C CFFC F00C 0DCC CCCF"            /* �����.�<���..��� */
	$"F0CC CDDC 0000 FCCC CCCC F0C0 C0DD CCCF"            /* ����..���������� */
	$"F0CC D0C0 C000 0FDD DDDF C00C 0C0D DCCF"            /* �����..����...�� */
	$"F0CD 0C0C 0000 0FFF FFFF C000 C0C0 DDCF"            /* ��.....����.���� */
	$"F0CD C0C0 0000 00CC CCCC C000 0C0C 0DCF"            /* ����...����....� */
	$"F0CD 0C0C 0000 0000 0000 00C0 C0C0 CDCF"            /* ��.........����� */
	$"F0CC D0C0 C0C0 000C 0C0C 0C0C 0C0C 0DCF"            /* ������.........� */
	$"F0CC CDDC 0C0D 0000 DDD0 C0CD C0C0 DCCF"            /* ����....�������� */
	$"F0CC CCCD DDDC DDDD CCCD DDDC DDDD CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'icl4' (-16455) {
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"F000 0000 0000 0000 0000 0000 0000 000F"            /* �............... */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CFFF FFFF CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC FCCC CCCC FCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC FCEE EEEC FCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CDD0 FCEC CC0C FCDD CCCC CCCF"            /* ���������.������ */
	$"F0CC CCCC D00D FCEC CC0C FDC0 DCCC CCCF"            /* �����.���.������ */
	$"F0CC CCCD 0000 FCD0 000C F00C 0DCC CCCF"            /* ����..��..�..��� */
	$"F0CC CCCD 0000 FCCC CCCC F0C0 CDCC CCCF"            /* ����..���������� */
	$"F0CC CCCD C000 FC3C CFFC F00C 0DCC CCCF"            /* �����.�<���..��� */
	$"F0CC CDDC 0000 FCCC CCCC F0C0 C0DD CCCF"            /* ����..���������� */
	$"F0CC D0C0 C000 0FDD DDDF C00C 0C0D DCCF"            /* �����..����...�� */
	$"F0CD 0C0C 0000 0FFF FFFF C000 C0C0 DDCF"            /* ��.....����.���� */
	$"F0CD C0C0 0000 00CC CCCC C000 0C0C 0DCF"            /* ����...����....� */
	$"F0CD 0C0C 0000 0000 0000 00C0 C0C0 CDCF"            /* ��.........����� */
	$"F0CC D0C0 C0C0 000C 0C0C 0C0C 0C0C 0DCF"            /* ������.........� */
	$"F0CC CDDC 0C0D 0000 DDD0 C0CD C0C0 DCCF"            /* ����....�������� */
	$"F0CC CCCD DDDC DDDD CCCD DDDC DDDD CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"F0CC CCCC CCCC CCCC CCCC CCCC CCCC CCCF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'ICN#' (-4032, purgeable, preload) {
	$"FFFF FFFF 8000 0001 8000 0001 8000 0001"            /* �����...�...�... */
	$"8000 0001 8000 0001 8000 0001 8007 F001"            /* �...�...�...�.�. */
	$"8008 0801 800B E801 806A 0B01 809A 0C81"            /* �...�.�.�j..��.� */
	$"810A 0841 8108 0841 810A 6841 8608 0831"            /* �..A�..A�.hA�..1 */
	$"8807 F019 9007 F00D 9000 0005 9000 0005"            /* �.�.�.�.�...�... */
	$"8800 0005 8610 E109 81EF 1EF1 8000 0001"            /* �...�.�.��.�... */
	$"8000 0001 8000 0001 8000 0001 8000 0001"            /* �...�...�...�... */
	$"8000 0001 8000 0001 8000 0001 FFFF FFFF"            /* �...�...�...���� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'ICN#' (128) {
	$"FFFF FFFF 8000 0001 8000 0001 8000 0001"            /* �����...�...�... */
	$"8000 0001 8000 0001 8000 0001 8007 F001"            /* �...�...�...�.�. */
	$"8008 0801 800B E801 806A 0B01 809A 0C81"            /* �...�.�.�j..��.� */
	$"810A 0841 8108 0841 810A 6841 8608 0831"            /* �..A�..A�.hA�..1 */
	$"8807 F019 9007 F00D 9000 0005 9000 0005"            /* �.�.�.�.�...�... */
	$"8800 0005 8610 E109 81EF 1EF1 8000 0001"            /* �...�.�.��.�... */
	$"8000 0001 8000 0001 8000 0001 8000 0001"            /* �...�...�...�... */
	$"8000 0001 8000 0001 8000 0001 FFFF FFFF"            /* �...�...�...���� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'ICN#' (-16455) {
	$"FFFF FFFF 8000 0001 8000 0001 8000 0001"            /* �����...�...�... */
	$"8000 0001 8000 0001 8000 0001 8007 F001"            /* �...�...�...�.�. */
	$"8008 0801 800B E801 806A 0B01 809A 0C81"            /* �...�.�.�j..��.� */
	$"810A 0841 8108 0841 810A 6841 8608 0831"            /* �..A�..A�.hA�..1 */
	$"8807 F019 9007 F00D 9000 0005 9000 0005"            /* �.�.�.�.�...�... */
	$"8800 0005 8610 E109 81EF 1EF1 8000 0001"            /* �...�.�.��.�... */
	$"8000 0001 8000 0001 8000 0001 8000 0001"            /* �...�...�...�... */
	$"8000 0001 8000 0001 8000 0001 FFFF FFFF"            /* �...�...�...���� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'ics#' (-4032, preload) {
	$"FFFF 8001 8001 83C1 83E1 8F39 9329 B2ED"            /* ���.�.����9�)�� */
	$"E3C7 C003 B4D3 9F7D 8001 8001 8001 FFFF"            /* ���.�ӟ}�.�.�.�� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'ics#' (128) {
	$"FFFF 8001 8001 83C1 83E1 8F39 9329 B2ED"            /* ���.�.����9�)�� */
	$"E3C7 C003 B4D3 9F7D 8001 8001 8001 FFFF"            /* ���.�ӟ}�.�.�.�� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'ics#' (-16455) {
	$"FFFF 8001 8001 83C1 83E1 8F39 9329 B2ED"            /* ���.�.����9�)�� */
	$"E3C7 C003 B4D3 9F7D 8001 8001 8001 FFFF"            /* ���.�ӟ}�.�.�.�� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'ics4' (-4032, preload) {
	$"FFFF FFFF FFFF FFFF FCCC CCCC CCCC CCCF"            /* ���������������� */
	$"FCCC CCCC CCCC CCCF FCCC CCFF FFCC CCCF"            /* ���������������� */
	$"FCCC CCFE EEFC CCCF FCCC DDFE CCFD DCCF"            /* ���������������� */
	$"FCCD 00FD CCFC DCCF FCDD C0FC FFFC DDCF"            /* ��.������������� */
	$"FDDC C0FF FFCC CDDF FDCC 000C CCCC CCDF"            /* ����������..���� */
	$"FCDD CD0C DDCD CCDF FCCD DDDD CDDD DDCF"            /* ���.������������ */
	$"FCCC CCCC CCCC CCCF FCCC CCCC CCCC CCCF"            /* ���������������� */
	$"FCCC CCCC CCCC CCCF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'ics4' (128) {
	$"FFFF FFFF FFFF FFFF FCCC CCCC CCCC CCCF"            /* ���������������� */
	$"FCCC CCCC CCCC CCCF FCCC CCFF FFCC CCCF"            /* ���������������� */
	$"FCCC CCFE EEFC CCCF FCCC DDFE CCFD DCCF"            /* ���������������� */
	$"FCCD 00FD CCFC DCCF FCDD C0FC FFFC DDCF"            /* ��.������������� */
	$"FDDC C0FF FFCC CDDF FDCC 000C CCCC CCDF"            /* ����������..���� */
	$"FCDD CD0C DDCD CCDF FCCD DDDD CDDD DDCF"            /* ���.������������ */
	$"FCCC CCCC CCCC CCCF FCCC CCCC CCCC CCCF"            /* ���������������� */
	$"FCCC CCCC CCCC CCCF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'ics4' (-16455) {
	$"FFFF FFFF FFFF FFFF FCCC CCCC CCCC CCCF"            /* ���������������� */
	$"FCCC CCCC CCCC CCCF FCCC CCFF FFCC CCCF"            /* ���������������� */
	$"FCCC CCFE EEFC CCCF FCCC DDFE CCFD DCCF"            /* ���������������� */
	$"FCCD 00FD CCFC DCCF FCDD C0FC FFFC DDCF"            /* ��.������������� */
	$"FDDC C0FF FFCC CDDF FDCC 000C CCCC CCDF"            /* ����������..���� */
	$"FCDD CD0C DDCD CCDF FCCD DDDD CDDD DDCF"            /* ���.������������ */
	$"FCCC CCCC CCCC CCCF FCCC CCCC CCCC CCCF"            /* ���������������� */
	$"FCCC CCCC CCCC CCCF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'ics8' (-4032, preload) {
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 FFFF FFFF F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 FFFC FCFC FFF6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 FAFA FFFC 2A2B FFFA FAF6 F6FF"            /* ��������*+������ */
	$"FFF6 F6FA 0000 FFFA 2B2B FFF8 FAF6 F6FF"            /* ����..��++������ */
	$"FFF6 FAFA F800 FFF6 FFFF FFF8 FAFA F6FF"            /* �����.���������� */
	$"FFFA FAF8 F800 FFFF FFFF F6F8 F8FA FAFF"            /* �����.���������� */
	$"FFFA F8F8 0000 00F6 F6F6 F6F8 F8F8 FAFF"            /* ����...��������� */
	$"FFF6 FAFA F8FA 00F8 FAFA F8FA F8F8 FAFF"            /* ������.��������� */
	$"FFF6 F6FA FAFA FAFA F6FA FAFA FAFA F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'ics8' (128) {
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 FFFF FFFF F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 FFFC FCFC FFF6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 FAFA FFFC 2A2B FFFA FAF6 F6FF"            /* ��������*+������ */
	$"FFF6 F6FA 0000 FFFA 2B2B FFF8 FAF6 F6FF"            /* ����..��++������ */
	$"FFF6 FAFA F800 FFF6 FFFF FFF8 FAFA F6FF"            /* �����.���������� */
	$"FFFA FAF8 F800 FFFF FFFF F6F8 F8FA FAFF"            /* �����.���������� */
	$"FFFA F8F8 0000 00F6 F6F6 F6F8 F8F8 FAFF"            /* ����...��������� */
	$"FFF6 FAFA F8FA 00F8 FAFA F8FA F8F8 FAFF"            /* ������.��������� */
	$"FFF6 F6FA FAFA FAFA F6FA FAFA FAFA F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'ics8' (-16455) {
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 FFFF FFFF F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 FFFC FCFC FFF6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 FAFA FFFC 2A2B FFFA FAF6 F6FF"            /* ��������*+������ */
	$"FFF6 F6FA 0000 FFFA 2B2B FFF8 FAF6 F6FF"            /* ����..��++������ */
	$"FFF6 FAFA F800 FFF6 FFFF FFF8 FAFA F6FF"            /* �����.���������� */
	$"FFFA FAF8 F800 FFFF FFFF F6F8 F8FA FAFF"            /* �����.���������� */
	$"FFFA F8F8 0000 00F6 F6F6 F6F8 F8F8 FAFF"            /* ����...��������� */
	$"FFF6 FAFA F8FA 00F8 FAFA F8FA F8F8 FAFF"            /* ������.��������� */
	$"FFF6 F6FA FAFA FAFA F6FA FAFA FAFA F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFF6 F6F6 F6F6 F6F6 F6F6 F6F6 F6F6 F6FF"            /* ���������������� */
	$"FFFF FFFF FFFF FFFF FFFF FFFF FFFF FFFF"            /* ���������������� */
};

data 'BNDL' (-4032) {
	$"5243 4232 0000 0001 4652 4546 0000 0000"            /* RCB2....FREF.... */
	$"0080 4943 4E23 0000 0000 0080"                      /* .�ICN#.....� */
};

data 'FREF' (-4032) {
	$"6164 6576 0000 00"                                  /* adev... */
};

data 'FREF' (128) {
	$"6164 6576 0000 00"                                  /* adev... */
};

data 'RCB2' (0, "Owner resource") {
    "ClassicShare UDP"
};

resource 'vers' (1) {
    0x00,
    0x01,
    release,
    0x00,
    verUS,
    "0.1",
    "ClassicShare UDP 0.1"
};


resource 'DLOG' (128, "ClassicShare UDP Options") {
    {64, 72, 232, 392},
    dBoxProc,
    visible,
    goAway,
    0x0,
    128,
    "ClassicShare UDP Options",
    centerMainScreen
};

resource 'DITL' (128, "ClassicShare UDP Options") {
    {
        {12, 12, 28, 300},
        CheckBox { enabled, "Bridge to EtherTalk" };

        {32, 12, 48, 300},
        CheckBox { enabled, "Bridge to LocalTalk" };

        {52, 12, 68, 300},
        CheckBox { enabled, "Enable full bridge (TODO)" };

        {72, 12, 88, 300},
        CheckBox { enabled, "Use node-map (TODO)" };

        {92, 12, 108, 300},
        CheckBox { enabled, "Use multicast bus (TODO)" };

        {112, 12, 128, 60},
        StaticText { enabled, "Debug:" };

        {112, 70, 128, 150},
        RadioButton { enabled, "Disabled" };

        {112, 152, 128, 228},
        RadioButton { enabled, "MacsBug" };

        {112, 230, 128, 300},
        RadioButton { enabled, "Serial" };

        {132, 12, 148, 300},
        CheckBox { enabled, "Trace packets (noisy)" };

        {152, 12, 168, 300},
        StaticText { enabled, "Status: unknown" };

        {172, 12, 204, 300},
        StaticText { enabled, "Full bridge can create loops. Node-map and multicast are disabled until implemented." };

        {208, 164, 228, 224},
        Button { enabled, "OK" };

        {208, 236, 228, 306},
        Button { enabled, "Cancel" };
    }
};

data 'dctb' (128) {
    $"0000 0000 0000 FFFF"
};

resource 'ALRT' (129, "ClassicShare UDP Error") {
    {80, 80, 200, 440},
    129,
    {
        OK, visible, sound1,
        OK, visible, sound1,
        OK, visible, sound1,
        OK, visible, sound1
    },
    alertPositionMainScreen
};

resource 'DITL' (129, "ClassicShare UDP Error") {
    {
        {16, 16, 80, 344},
        StaticText { enabled, "^0" };

        {88, 140, 108, 220},
        Button { enabled, "OK" };
    }
};

resource 'ALRT' (130, "ClassicShare UDP Debug") {
    {80, 80, 200, 440},
    130,
    {
        OK, visible, sound1,
        OK, visible, sound1,
        OK, visible, sound1,
        OK, visible, sound1
    },
    alertPositionMainScreen
};

resource 'DITL' (130, "ClassicShare UDP Debug") {
    {
        {16, 16, 80, 344},
        StaticText { enabled, "ClassicShare UDP: SelectADEV reached." };

        {88, 140, 108, 220},
        Button { enabled, "OK" };
    }
};
