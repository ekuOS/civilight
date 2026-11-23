# Civilight development policy

- Write all project scripts in Dart, not shell. Invoke external commands from Dart with explicit argument lists.
- Do not commit `.ebuild` files to this repository. Store each local ebuild as structured `NAME.ebuild.json` metadata and install operations, not shell source or a list of source lines. During the image build, Dart generates `.ebuild` files in the staged Portage repository, not in the checkout.
- Commit changes frequently in small, coherent commits. Keep unrelated changes in separate commits.
- After every push, monitor the CI runs for the pushed commit until they finish. Report the results, link to the runs and relevant artifacts, and investigate any failures.
