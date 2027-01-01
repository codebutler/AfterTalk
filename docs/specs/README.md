# Books and standards

AfterTalk's code names the books below where it follows them. They belong to Apple, the IEEE and others, so they are not in this repository. If you want to check a reference, get the book from its source and put it in this folder under the name in the last column. Git ignores those files.

The `.txt` files that [AGENTS.md](../../AGENTS.md) names are the plain text of the same books. You can make them with `pdftotext -layout`.

## AppleTalk

| Title | Where to get it | File here |
| --- | --- | --- |
| *Inside AppleTalk*, Second Edition. Sidhu, Andrews and Oppenheimer, Addison-Wesley, 1990, ISBN 0-201-55021-0 | Libraries and used book shops | `appletalk/Inside_AppleTalk_Second_Edition_1990.pdf`, and one `.txt` file per chapter |
| *AppleTalk Filing Protocol Version 2.1*. AppleShare 3.0 Developer's Kit, Apple, 1992 | Old Apple developer CDs | `appletalk/AppleTalk_Filing_Protocol_Version_2.1.pdf` |
| *Macintosh EtherTalk and Alternate AppleTalk Reference*. Draft, Apple, December 11, 1987 | Archives of Apple documents | `inside-macintosh/Networking/EtherTalk_and_Alternate_AppleTalk_Reference_19871211.pdf` |
| *IPTalk* and *IPTnnl* user documents | They came with these two programs for MacTCP | `iptalk/` |
| IEEE Std 802.2, 1998 Edition, *Logical Link Control* | [IEEE](https://standards.ieee.org/ieee/802.2/1048) | `appletalk/IEEE_802_2_1998.pdf` |

## Inside Macintosh

Apple still has most of these on its website.

| Book | Chapters we use | Folder here |
| --- | --- | --- |
| *Networking* | [Preface](https://developer.apple.com/legacy/library/documentation/Mac/pdf/Networking/Preface.pdf), [1 Introduction to AppleTalk](https://developer.apple.com/legacy/library/documentation/Mac/pdf/Networking/Introduction_to_AppleTalk.pdf), [3 NBP](https://developer.apple.com/legacy/library/documentation/Mac/pdf/Networking/NBP.pdf), [4 ZIP](https://developer.apple.com/legacy/library/documentation/Mac/pdf/Networking/ZIP.pdf), [6 ATP](https://developer.apple.com/legacy/library/documentation/Mac/pdf/Networking/ATP.pdf), [7 DDP](https://developer.apple.com/legacy/library/documentation/Mac/pdf/Networking/DDP.pdf), [8 ASP](https://developer.apple.com/legacy/library/documentation/Mac/pdf/Networking/ASP.pdf), [9 AFP](https://developer.apple.com/legacy/library/documentation/Mac/pdf/Networking/AFP.pdf) | `appletalk/` |
| *Networking* | [10 LAP Manager](https://developer.apple.com/legacy/library/documentation/Mac/pdf/Networking/LAP_Manager.pdf), [12 Multinode Architecture](https://developer.apple.com/legacy/library/documentation/Mac/pdf/Networking/Multinode_Architecture.pdf) | `inside-macintosh/Networking/` |
| *Devices* | [1 Device Manager](https://developer.apple.com/legacy/library/documentation/mac/pdf/Devices/Device_Manager.pdf), [2 Slot Manager](https://developer.apple.com/legacy/library/documentation/mac/pdf/Devices/Slot_Manager.pdf) | `inside-macintosh/Devices/` |
| *Memory* | [1 Introduction to Memory Management](https://developer.apple.com/legacy/library/documentation/mac/pdf/Memory/Intro_to_Mem_Mgmt.pdf), [2 Memory Manager](https://developer.apple.com/legacy/library/documentation/mac/pdf/Memory/Memory_Manager.pdf) | `inside-macintosh/Memory/` |
| *Processes* | [2 Process Manager](https://developer.apple.com/legacy/library/documentation/mac/pdf/Processes/Process_Manager.pdf), [7 Segment Manager](https://developer.apple.com/legacy/library/documentation/mac/pdf/Processes/Segment_Manager.pdf) | `inside-macintosh/Processes/` |
| *Operating System Utilities* | [1 Gestalt Manager](https://developer.apple.com/legacy/library/documentation/mac/pdf/Operating_System_Utilities/Gestalt_Manager.pdf) | `inside-macintosh/Operating_System_Utilities/` |
| *Macintosh Toolbox Essentials* | [The whole book](https://developer.apple.com/legacy/library/documentation/mac/pdf/MacintoshToolboxEssentials.pdf) | `inside-macintosh/` |
| *Networking With Open Transport*, version 1.3, 1997 | The whole book | `inside-macintosh/NetworkingOT/` |
| *SpInside Macintosh*, May 1992, a collection of Apple's technical notes | The whole collection | `sp-inside-macintosh/` |

## Our own notes

- [Apple Network Assistant protocol](appletalk/Apple_Network_Assistant_Protocol.md)
- [What we found in Apple's own software](../reverse-engineering/INDEX.md)

The code also cites RFCs, which are at [rfc-editor.org](https://www.rfc-editor.org/).
