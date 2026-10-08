# pachunk

`pachunk` is a file deduplication, packing, and in-place installation tool for the Flutter ecosystem:

1. **Deduplication & Packing**: Packs a target directory using FastCDC content-defined chunking, zip/jar normalization, and binary decomposition, compressed with Zstandard (`zstd`).
2. **In-Place Installation & Upgrades**: Installs, upgrades, and downgrades a target directory by reading the chunk manifest, diffing local copies, and downloading only the required chunk bytes from the packfile.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for details on how to contribute to this repository and sign the Google Contributor License Agreement (CLA).

## License

This project is licensed under the BSD 3-Clause License — see the [LICENSE](LICENSE) file for details.

## Security & Vulnerability Rewards Program

Eligibility for the [Google Open Source Software Vulnerability Rewards Program](https://bughunters.google.com/open-source-security) is determined by the [Google Open Source Software Vulnerability Reward Program Rules](https://bughunters.google.com/about/rules/open-source/google-open-source-software-vulnerability-reward-program-rules).
