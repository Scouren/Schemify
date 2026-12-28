# Checks

Runs DRC, ERC, LVS and parasitic extraction on a layout, and shows each finding in the Checks panel, on the
schematic and on the layout.

| Check | Programs |
|---|---|
| DRC | KLayout, Magic, GPurify, Calibre |
| ERC | KLayout, GPurify, Calibre |
| LVS | Magic with netgen, KLayout, GPurify, Calibre |
| PEX | Magic, GPurify, Calibre |

Install the open ones, or name your own copy, on the Layout tab, where you also pick which one runs each
check. The kit's own rule decks are used unless you name another.

Calibre, Pegasus, Assura and IC Validator run from your own licensed install, here or on a server you reach
over ssh. A rule a tool skipped is never counted as passed.
