# Repository checks

Use macOS with Xcode and Python 3. Run `bash .github/check.sh` from the repository root. The same command runs on pull requests and pushes to main.

Swift Format checks tracked Swift files. Treat compiler warnings as errors. Require 100% of executable lines across Sources, Shared, Apps/macOS/Sources. Check function and branch counts where LLVM supplies them. Xcode line reports do not establish branch coverage. Missing files fail the check.
