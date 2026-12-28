# Interoperate

What PDK downloads, xschem and Virtuoso go through. It is a program of its own, `schemify-interop`,
installed beside Schemify.

| It does | Where |
|---|---|
| Lists and downloads SKY130, GF180MCU and SG13G2, and imports their symbols | the store's PDKs tab |
| Reads a kit that stays on a server: the names and parameters of its devices | the store's PDKs tab |
| Moves designs to and from xschem and Cadence Virtuoso, with a report of what did not cross | Tools, and the agent |

Downloads run [ciel](https://github.com/fossi-foundation/ciel), the open kits' own installer, in a
Python environment Schemify makes for it.
