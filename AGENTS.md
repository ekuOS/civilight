# Civilight development policy

- Write all project scripts in Dart, not shell. Invoke external commands from Dart with explicit argument lists.
- Do not commit `.ebuild` files to this repository. Store each local ebuild as structured `NAME.ebuild.json` metadata and install operations, not shell source or a list of source lines. During the image build, Dart generates `.ebuild` files in the staged Portage repository, not in the checkout.
- Make frequent, small, coherent signed commits (`git commit -S`). Keep unrelated changes in separate commits.
- `gitlab.nexryai.me` is protected by Cloudflare Access. Use `http://127.0.0.1:8081/api/v4/…` for GitLab API requests. The local proxy is a reverse proxy: replace the URL base instead of passing it to `curl --proxy`.
- After every push, monitor the CI runs for the pushed commit until they finish. Report the results, link to the runs and relevant artifacts, and investigate any failures.
