# Third-Party Notices

ai-engkit's own code is licensed under the MIT License (see [LICENSE](./LICENSE)).
That license covers **this project's own code only**. It does not relicense any
third-party component listed below, and it cannot grant rights the project does
not hold.

This file lists the third-party components that are **bundled, vendored, or
derived from** in this repository or in the container image it builds, together
with the license terms those components require us to pass on. Components that
are merely installed by a package manager at build time (apt, npm, Go, or
prebuilt binaries) are distributed under their own licenses; the complete
inventory is the `Dockerfile` plus the package-manager metadata of the image.

## Summary

| Component | Source / version | License | How it is used here |
|---|---|---|---|
| superpowers | github.com/obra/superpowers | MIT | Cloned at image build time into `/opt/opencode/baked-plugins/superpowers`. |
| openchamber-git-graph | github.com/MltStephane/openchamber-git-graph `v1.2.0` | MIT | Cloned at image build time into `/opt/openchamber/extensions/git-graph`; deployed at container start into the OpenChamber data dir and pre-registered with its `service` capability granted (read-only `git`). |
| @code-yeongyu/comment-checker | 0.8.x | MIT | Installed globally in the image. |
| karpathy-guidelines | ai-engkit baked skill, derived from Andrej Karpathy's public observations | MIT | Ships in `.opencode/baked-skills/karpathy-guidelines/`. |

## MIT components

The MIT-licensed third-party components bundled or derived from are:

- **superpowers** — Copyright (c) its authors (github.com/obra/superpowers)
- **openchamber-git-graph** — Copyright (c) 2026 Stéphane MULOT (github.com/MltStephane/openchamber-git-graph)
- **@code-yeongyu/comment-checker** — Copyright (c) code-yeongyu
- **karpathy-guidelines** — derived from Andrej Karpathy's publicly shared
  observations, as declared `license: MIT` in its `SKILL.md`

They are distributed under the following terms:

```text
MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
