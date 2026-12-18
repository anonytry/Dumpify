# Dumpify

Android firmware dump tool powered by GitHub Actions.

## Quick Start (local)

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/anonytry/Dumpify/master/bootstrap.sh)"
```

## Direct Action (GitHub UI)

1. Fork this repo
2. Add secret `USER_TOKEN` (PAT with repo contents write)
3. Open Actions -> `Dump` -> `Run workflow`
4. Paste ROM/OTA URL and run (`force` only for same-build re-dump)

## Notes

- Token is used for workflow trigger/push; not stored in repo.
- Dump is pushed as a new branch in the same repo.
- Large/sensitive files may be skipped or compressed (`.zst`).

## Credits

Based on [dumpyara](https://github.com/Jiovanni-dump/dumpyara).
