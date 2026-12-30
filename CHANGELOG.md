# Changelog

## [Unreleased]

### Fixed

- Showing a verification error when `Compiler` does not define `TrimVerifier.mapssavaluetypes` (Julia 1.13)
- Validation on Julia 1.14, where `Compiler` no longer defines `TRIM_SAFE` nor runs the verifier during inference
- Printing of colored types on Julia 1.14

## [0.1.5]

### Fixed

- Switch to JuliaC as trim fixes backend
- Fix Julia 1.13 compatibility for ABI change

## [0.1.4]

### Fixed

- Can't run outside of VSCode

### Added

- Show warning if inlining is disabled

## [0.1.3]

### Fixed

- Inverted logic in `apply_fixes`
- Problems with Julia 1.12.* versions
- Compatibility with different Compiler implementations

### Added

- Configuration option for how many errors and warnings shall be printed
- Functions with single implementation can be specified by name only (without signature)

## [0.1.2]

### Added

- Control colorization with `color`
- By default print only first error, control with `only_first_error`.
- Implement `progress_bar` option, also checking if it is running in CI.
- Rename macro to `@validate`.
- Make function `validate` public.

## [0.1.1]

### Added

- Add progress bar to visualize progress ([#4]).
- Add coloring to the output to highlight problematic types ([#5]).
