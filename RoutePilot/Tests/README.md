# Test blocks

Place each test in its own folder under `Tests/`. A test folder can contain an optional `banner.jpg` and a `mode.lua` file. The file must return a table with `name`, optional `label` and `banner`, and a `run(context)` function. The context exposes route accessors, car/simulation accessors, status reporting and logging. A missing banner is valid and produces a plain title card. Test blocks are discovered independently from gameplay modes.
