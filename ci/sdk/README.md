# SDK CI and release qualification

**SDK build and smoke test** runs on Ubuntu 24.04 for pushes and pull requests targeting `zllvm-sdk`. It verifies the published G2.1 compiler, builds the backend at [the pinned commit](backend.rev), builds the driver and Aro frontend from this checkout, and compiles and runs GNU C and ReleaseFast Zig programs. The Zig invocation selects the newly built provider explicitly. The branch's source-build instructions use the same build script.

**SDK archive** runs on manual dispatch or a push of an `sdk-*` tag. It builds a static GNU assembler from the pinned Ubuntu source package, generates indexes for the plain and stripped GNU compiler runtimes, packages the SDK and corresponding sources, and verifies the extracted tools and runtime selection. The final smoke test runs GNU C, ReleaseFast Zig and a static musl executable. The Actions artifact is named `sdk-candidate-<commit>` and is retained for 30 days.

## Qualify and promote a candidate

Download the artifact from the archive workflow run and unzip it into an empty directory. The SDK tarball, source archives, assembler source package, checksums and build provenance are all in that directory. By default the suite checks the artifact against the current Zig checkout. To qualify an earlier archive with a newer test harness, set `SDK_CANDIDATE_REV` to the commit of the archive workflow run. The harness reads the backend pin from that commit and verifies both revisions against the packaged provenance.

Run the release suite on the integration host. The pinned backend requires its audited stage4 executable, matching Git source, LLVM 22 reference tools, the backend's validation utilities, a Zig 0.17.0 development compiler and at least 20 GB free at admission. The host recipe uses Docker and the established integration layout (tools in `$HOME/bin`, bootstrap in `$HOME/.zig`). It mounts private source checkouts at the historical fixture paths and records build products through the backend's managed validation launcher. The backend and Zig checkouts must contain the pinned revisions. The Zig checkout supplies `build/stage4/bin/zig`. [Backend integration environment](https://github.com/alogic0/z-llvm/blob/94b8e559099b0ca238358459b55836cf2276dd80/docs/environment.md)

```sh
ci/sdk/qualify.sh /absolute/path/to/unpacked-artifact /absolute/path/to/z_llvm /absolute/path/to/ziglang
```

The command prints its evidence directory. It checks that all 17 serial gates passed with fresh real rows and that the integrated tests used the extracted provider. A successful managed result and `qualified-assets.txt` bind the SDK tarball and its checksum list to this run.

For publication, use a tag on the tested Zig commit. With GitHub CLI authenticated, the following command checks the tag, qualification receipt and downloaded bytes before uploading the original assets to a draft release. Review the draft in GitHub and publish it when ready.

```sh
ci/sdk/draft-release.sh "$tag" /absolute/path/to/unpacked-artifact /absolute/path/to/qualification-evidence
```
