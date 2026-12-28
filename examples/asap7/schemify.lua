---@type schemify.Project
return {
  libs = {
    { name = "cells", path = "." },
    { name = "asap7", path = ".schemify/pdks/asap7/local/lib/asap7" },
    { name = "tech", map = ".schemify/pdks/asap7/local/tech.map" },
  },
  set = {
    PDK_ROOT = "kits/asap7",
    PDK_MODELS = ".schemify/pdks/asap7/local/models/corners.lib",
  },
}
