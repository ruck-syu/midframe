# Third-Party Notices

Midframe incorporates or adapts code and libraries from the following open-source projects.

## Practical-RIFE (MIT License)

The teacher model architecture in `ml/midframe_ml/rife_teacher.py` is adapted from [Practical-RIFE](https://github.com/hzwer/Practical-RIFE) and is used strictly as a frozen teacher for distillation during training.

```
MIT License

Copyright (c) 2021 hzwer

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

## Website Dependencies

The project website in `website/` uses the following open-source packages (see `website/package.json` and `website/package-lock.json` for exact versions and individual licenses):

- **Next.js** — MIT License
- **React / React DOM** — MIT License
- **Three.js** — MIT License
- **Motion** — MIT License
- **Fontsource** (`@fontsource-variable/pixelify-sans`, `@fontsource-variable/plus-jakarta-sans`) — MIT / SIL OFL 1.1
- **Tailwind CSS** — MIT License
- **TypeScript** — Apache License 2.0
