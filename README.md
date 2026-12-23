# flop-seat-tools

Small tools for operators of an active FLOP **testnet** validator seat. Not an official FLOP release.

**As of 23 December 2026** the FLOP team asks operators in [flop-labs/network#2399](https://github.com/flop-labs/network/issues/2399#issuecomment-7988733949) not to change the `da-validator` / `da-ingress` pair or the bundle settings, including a restart of that pair ([scope](https://github.com/flop-labs/network/issues/2399#issuecomment-7991744777)). An `OK` from restart-window does not override that, and neither tool tells you to restart. Check that issue for newer instructions first.

## restart-window

Answers one question for a testnet validator seat: is now a good moment to restart the node, for example to swap the image?
It only reads the chain. It needs the seat address, not a key, and it never sends a transaction.

The API of [flop.trackingport.com](https://flop.trackingport.com/api/v1/validators) already shows which seats are producers now, producers next and finality committee members. This tool combines such data into one answer and exit code for one seat.

```sh
npm ci --ignore-scripts        # Node.js 20 or later
node restart-window.cjs <seat address>
node restart-window.cjs <seat address> --watch    # wait until the answer is OK, at most 6 hours
```

```
seat               <seat address>
runtime            flop-testnet/1014058
block              1869147 (6 s old, 4 not finalized yet, 1.32 s per block)
session            2076: 147 of 900 blocks left (about 3 min)
committee now      yes (slot 8)
committee next     not shown by this tool
producer now       no
producer next      yes (next epoch starts in about 2515 blocks, 55 min)
reward payout      block 1900800, in 31648 blocks (about 11.6 h)

WAIT: the seat is on the finality committee of this session. Check again in 148 blocks (about 3 min)
```

| Option | Meaning |
| --- | --- |
| `--rpc <ws url>` | Node to use. Default `wss://testnet.flop.network`. |
| `--need <blocks>` | Blocks you need for the restart. Default 300. In replies about moving an archive validator to a pruned one, the FLOP team advised keeping the stop under 300 blocks ([#539](https://github.com/flop-labs/network/issues/539#issuecomment-7879533687), [#1107](https://github.com/flop-labs/network/issues/1107#issuecomment-7866718103)). |
| `--watch` | Check again at least every 5 minutes, and exit once it is OK. |
| `--json` | One line of JSON. |

| Answer | Exit code | Meaning |
| --- | --- | --- |
| `OK to restart now` | 0 | None of the `WAIT` conditions below apply: nothing is scheduled for this seat in that window. It does not override what the FLOP team asks operators to do. |
| `WAIT` | 10 | At least one applies. The reasons and when to check again are printed. |
| `UNKNOWN` | 20 | A value the decision needs could not be read, has changed, or two sources disagree. Do not treat it as OK. |
| error | 2 | Bad input, wrong chain or no connection. |

In a script, go ahead only on exit code 0.

**What it checks** (written for runtime `flop-testnet/1014058`):

- **Finality committee.** The FLOP team asks operators to swap outside a committee session ([#1556](https://github.com/flop-labs/network/issues/1556#issuecomment-7910400074)). Up to 100 seats, drawn again every 900 blocks (`aleph.currentCommittee`, matched to seats with `aleph.authorityKeys`). The list is compared with the runtime call `AlephApi.authorities` and with the newest finality proof. `WAIT` if the seat is on it, if fewer than `--need` blocks are left in the session, or if the seat was on the previous committee and that session is not finalized yet.
- **Block producers.** 32 seats, drawn for every 3,600 one-second slots, about an hour (`producerCommittee.producerCommittee`, compared with BABE's authorities). The next list is already on chain. `WAIT` if the seat is producing now or starts within `--need` blocks.
- **Reward payout.** Every 86,400 blocks (1,814,400, then 1,900,800, and so on). At the three payouts from 1,641,600 to 1,814,400, the committee members of the block just before the payout, except those without a session key, received 10% more. The chain's constants say downtime over 300 blocks can jail a seat for at least 3,600 blocks, so the answer is `WAIT` when a payout is closer than `--need` plus 3,600 blocks. This is a precaution: we have not confirmed a case of it happening. `UNKNOWN` if the last payout or these constants cannot be read, or if the last payout was not at a multiple of 86,400.
- **Node state.** `WAIT` if finality is more than 60 blocks behind. `UNKNOWN` if the node says it is syncing three times in a row, its latest block is over 60 seconds old once everything is read, blocks are so slow that the restart could reach a producer epoch not drawn yet, or the address is not an active seat.

**What it cannot tell you:**

- What to do with a node that has stopped importing blocks. Do not wait for an `OK` then: the FLOP team's advice is to save the log and the heights, and then restart only the `validator` service ([#2826](https://github.com/flop-labs/network/issues/2826#issuecomment-7946929113)).
- Whether the seat is on the **next** committee. The chain fixes the seed for that draw shortly before the session starts, but this tool does not work the result out. A restart that runs past the end of the session can overlap with committee duty.
- How long your node needs to stop, start and catch up. That differs per node; raise `--need` if yours is slow.
- The health of your node, or whether the new image works. It also does not look at duties other than these two, such as serving data availability.

Times are estimates from the last 200 blocks. All "blocks left" are counted from now: the blocks that should have followed since the latest one the node knows are already taken off. A producer epoch ends by time, not by block count, so the tool counts on only 60% of the blocks it estimates are left in it. If a host runs several seats, check each address.
`--at <block>` runs the same decision on a past block and is only for checking the tool.
If the public RPC refuses the connection, retry after a minute or use your own node.

## evidence.sh

Saves a seat's logs, block heights and memory figures before a restart. Recreating a container deletes its Docker log. It only reads: nothing is started, stopped or executed in a container.

```sh
bash evidence.sh --dir /path/to/bundle [--since 2h] [--out ~/flop-evidence]
```

It writes `flop-evidence-<UTC time>-<block>.tar.gz` (mode 600) and a summary of at most 20 lines. It still works when the RPC is dead or a container has stopped.

**Keep the archive private and post only the summary**, after reading it yourself. The FLOP team asks for full logs when it needs them. IP addresses are not removed, neither yours nor your peers'.

Contents: logs of the three containers (newest 50 MB each), selected `docker inspect` fields (never the environment), `docker stats`, node flags, `system_health`, `system_syncState`, `system_version`, best and finalized headers at the start and end, `free`, `df`, `uptime`, kernel out-of-memory lines and clock offset. The kernel log is often readable only by root or the `adm` group; the summary says so when it is not.

**Replaced by `<redacted>`:**

- the value of every `.env` variable that is not on the script's list of public ones (image, port, address, peer and pruning settings), if it is 8 characters or longer. This covers any letter case, values with or without `0x`, quotes, escapes, `$$`, `export`, several lines, and assignments with a secret-sounding name that are commented out
- everything after `suri`, `seed`, `mnemonic`, `secret phrase` and similar words or flags: the whole quoted value, or the rest of the line if there are no quotes. Ordinary messages that contain these words lose their end too, and a block hash behind `seed` goes with it
- 12 or more words of 3 to 8 letters in a row, in any letter case, separated by spaces, tabs, commas, quotes, dashes, numbering, `\n`, `\u0020`, no-break spaces or terminal control sequences, or all by the same `:`, `/` or `.`, with a derivation path or password behind them. Now and then this hits a normal sentence
- 64 or more hex digits that start within 34 characters after `seed`, `secret`, `mnemonic`, `suri`, `private key`, `node key`, `password` or `passphrase`
- the values of flags that end in `key`, `auth`, `password`, `password-filename`, `token` or `secret`, such as `--node-key`, `--rpc-auth` and `--api-key`, and of `password=`, `token:`, `api_key=`, `Bearer ...`, `Authorization: ...`, `Cookie: ...` and similar. Without quotes the value ends at the next space (`Authorization` and `Cookie`: at the end of the line), so anything attached to it goes too
- `key`, `apikey`, `api_key`, `token`, `access_token`, `secret`, `password` and `auth` in the query of a URL, and JSON web tokens (`eyJ...`)
- the path of webhook URLs (hosts starting with `hooks.`, and addresses with `webhook` in the host or path), Telegram bot tokens, GitHub and Slack tokens, and `user:password@` and `token@` inside URLs

At the end a second check, which reads `.env` in a different way, searches the finished files for these values. If it finds one, nothing is saved and the variable's name is printed.

**`.env` values that stay visible**, because removing them would empty the output:

- values shorter than 8 characters
- the words `validator`, `da-validator`, `testnet`, `production`, `localhost` and a few more (`COMMON` in the script), and image addresses with a digest
- unless the variable name contains `KEY`, `TOKEN`, `PASS`, `SECRET`, `SEED`, `AUTH` or a similar word (`SENSITIVE` in the script): one plain word of up to 12 letters, whole numbers, anything that is part of a public value, and image names, versions and tags in variables that end in `_IMAGE`, `_VERSION` or `_TAG`. A password such as `correcthorse` in a variable called `THING` is therefore **not** removed

Terminal colours and other control sequences are taken out of all files, and `\u0020`, `\u00a0`, `\u0026` and `\u003d` are written as the characters they stand for.

**Not recognised:**

- a key in hex without one of the words above in front of it, such as `sk=0x...` or `signer=...`, if it is not in `.env`. Hex keys cannot be told from block hashes
- encoded forms: base64, percent-encoding of anything but the spaces in a mnemonic, and double percent-encoding
- a mnemonic split over several log lines, in a language other than English, numbered like `#1` or `01=`, or with fewer than 12 words and no such word before it
- `.env` values shorter than 8 characters, and single parts of a value
- a password written as plain text, as in "the password is ...", a token in the path of a URL that is not a webhook, and a URL password with an unescaped `/` in it

The second check only looks for `.env` values, and not for single parts of a list or URL. Block hashes, peer IDs, IP addresses and your container names stay. **Read the files yourself before you post them.**

If the script is killed with `kill -9`, a work folder named `.evidence.*` (mode 700) stays in the output directory. Its files are redacted, but the last check has not run on them, so delete it.

## Tests

```sh
bash tests/run.sh                    # evidence.sh; needs bash 4 and jq
node tests/restart-window.test.cjs   # restart-window; uses only 127.0.0.1
```

The first uses a fake `docker` and a fake node RPC, touches no real container and leaves its work files in `$TMPDIR`. The second runs the decision on made-up chain values and makes every single read fail in turn: apart from values that are only quoted in the text or have a second source, none of them may end in `OK`. It also starts the tool against local servers that drop the connection, to check that a token in `--rpc` is never printed. Both print the number of checks that passed and failed.

Independent tools without warranty. MIT licensed, see [LICENSE](LICENSE).
