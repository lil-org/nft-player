Avoid code comments except for TODOs or essential context.

Run all NFT Player builds, tests, simulator commands, and project verification in the dedicated headless NFT Player VM via `scripts/test.sh`. Use `scripts/test.sh exec <command> ...` for other guest commands. Never run these directly on the working Mac or in Big Wallet's VM. If the NFT Player VM is unavailable, repair the setup or report the blocker. Do not open a viewer or fall back to host execution.
