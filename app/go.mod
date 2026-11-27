module github.com/zenith-ai/checkout-platform/app

// Pinned to a patch version, and deliberately the same version the builder
// image provides, so CI's `go test` and the image build use one toolchain. CI
// reads this file (`go-version-file: app/go.mod`) rather than carrying its own
// version string -- two places to state a version is one place to get it wrong.
//
// There is no `require` block and no go.sum, because the dependency graph is
// empty on purpose (see main.go). That is the strongest supply-chain statement
// this service can make: there is no third-party code in the artifact.
go 1.26.11
