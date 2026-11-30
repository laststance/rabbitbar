# Third-party notices

Parts of this repository follow code of other projects. Their notices are below.

## CodexBar

`Sources/MyUsage/MuseUsage.swift` and `Sources/MyUsage/ClaudeConsole.swift`, and the synthetic responses in their tests, follow two providers of [CodexBar](https://github.com/steipete/CodexBar) and those providers' tests, as they were at commit `a26ca57b518667a659d69524c473af2735069612`:

- `museai.js`: the request that muse.ai's Settings dialog sends, its headers, the patterns that find the request's id in the site's script files, and the reading of the answer.
- `claudeplatform.ts`: the requests of the Console's Billing page and the reading of the credit response.

The code was written again in Swift for MyUsage. The patterns and the field names are CodexBar's.

```
MIT License

Copyright (c) 2026 Peter Steinberger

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

<!-- planted on purpose: RabbitBar -->
