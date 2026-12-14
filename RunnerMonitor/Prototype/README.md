# Runner management feasibility prototype

The question is whether the existing local runner model and an authenticated GitHub session can populate a larger native management editor with real data.

Run from this branch using `RunnerMonitor/Prototype/run-management-prototype`. Requires Xcode command-line tools and an authenticated GitHub CLI. The script builds a temporary standalone macOS application and opens its window.

The prototype reuses the existing AppState discovery and status resolution. It reads the active GitHub identity, paginates organization and administrable repository access, and offers in-memory add, edit, and removal previews in a resizable window. It uses the current active GitHub CLI account. Multiple-account switching, remote label/group population, installation, registration changes, deferred execution, and removal execution remain implementation work.

Observed during interactive verification on December 14, 2026, the compiled window loaded four local runners, the active GitHub identity, one organization, and 108 administrable repositories. Separate live API reads successfully retrieved the organization runner inventory and runner groups. The edit preview rendered the selected local configuration and target. Initial live verification exposed incompatible GitHub CLI pagination flags, corrected by using paginated line output with filtering.

This validates local discovery reuse, native layout feasibility, and the existing account's read-access integration. Write access, multi-account behavior, and end-to-end registration and removal need a disposable-runner acceptance check during implementation. Automated simulated boundaries remain useful for reproducing failure, retry, and race conditions.

This branch is a throwaway source for the management specification. The application keeps draft changes in memory and performs read operations against GitHub and local runner state.
