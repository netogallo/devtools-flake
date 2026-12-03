# This module should convert the configuration into the
# respective outputs as done by other modules in this repository.
# In particular, it should do the following:
# 1. Build ferngeist from source, it is a go project, so use the corresponding
#   nix tooling for go projects
# 2. Expose a flake application that runs the main ferngeist program
# 3. Expose a nixos module that allows sandboxes to include ferngeist.
#
# Look at the opencode module of this repository for examples.
