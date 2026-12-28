# Checks

Runs DRC, ERC, LVS and parasitic extraction on a layout, and shows each violation in the Checks
pane, on the schematic and on the layout.

| Check | Programs |
|---|---|
| DRC | KLayout, Magic, Calibre |
| ERC | KLayout, Calibre |
| LVS | netgen, KLayout, Calibre |
| PEX | Magic, Calibre |

The kit's own rule decks are used where it has them. Pick another program, or your own deck, per
check on the store's Layout tab. Calibre runs on your own server over ssh; its licence is yours.
