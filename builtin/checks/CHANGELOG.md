# Changelog

## 0.1.1

- An LVS is clean only when the pins and the device sizes match too. Before, Magic's could be clean with a pin missing or
  a transistor of the wrong width.
- A label on two pieces that do not touch is a mismatch.
- KLayout's could be clean with two pins swapped or one without a label: their names are compared now.
- KLayout's LVS works on SKY130: its script did not understand the netlist, so every correct layout failed.

## 0.1.0

- DRC, ERC, LVS and PEX through KLayout, Magic, netgen and Calibre.
