## Summary

What this PR does and why.

## Change type

- [ ] Bug fix
- [ ] New feature
- [ ] Documentation
- [ ] Security-related (describe the threat-model change in the PR body)

## Checklist

- [ ] Changes touching `install.sh` embedded copies have been re-injected with `tools/inject.ps1`
      (embedded copies byte-identical with the authoritative sources)
- [ ] JS changes pass `node --check`
- [ ] New commands / config options are reflected in `README.md`, `README.zh-CN.md`,
      `docs/operations.md`, and the CLI usage help
- [ ] No keys, pairing codes, real URLs, or cookie contents in the diff
- [ ] Security-related changes update `SECURITY.md` (threat model or known limitations)
