# Recipe: let your agent see your Mac's screen

This page is for lifting one part of [this Firstmate fork](https://github.com/rub-a-dub-dub/firstmate/blob/069de0d88d91069ecf49c62f673385b7906a983b/docs/fork-additions.md) into your own project.
Give it to your own AI agent; the [prompt](#prompt-to-paste) is at the end.

## What you get

A command that takes a picture of each display on a Mac and has Claude describe it or answer a question about it.
A small app of its own holds the macOS permission, so your terminal and everything started from it doesn't need it.

It needs macOS 14 or later, Apple's Command Line Tools, Python 3, and Claude Code installed and signed in.

## What to take

Every link is to one fixed version, so the files can't change under you.
The code is under the [MIT license](https://github.com/rub-a-dub-dub/firstmate/blob/069de0d88d91069ecf49c62f673385b7906a983b/LICENSE); keep its notice with what you copy.

| File | Take |
| --- | --- |
| [`bin/fm-screen-helper.swift`](https://github.com/rub-a-dub-dub/firstmate/blob/069de0d88d91069ecf49c62f673385b7906a983b/bin/fm-screen-helper.swift) | The app that takes the pictures. Leave out its typing and Skydive parts, listed below. |
| [`bin/fm-screen-typing.swift`](https://github.com/rub-a-dub-dub/firstmate/blob/069de0d88d91069ecf49c62f673385b7906a983b/bin/fm-screen-typing.swift) | Only the function `screenLocked()`. Paste it into the helper. |
| [`bin/fm-screen-helper.plist`](https://github.com/rub-a-dub-dub/firstmate/blob/069de0d88d91069ecf49c62f673385b7906a983b/bin/fm-screen-helper.plist) | All of it, with your own identifier and names. |
| [`bin/fm-screen.py`](https://github.com/rub-a-dub-dub/firstmate/blob/069de0d88d91069ecf49c62f673385b7906a983b/bin/fm-screen.py) | The command. Take `Refused`, `scratch`, `helper`, `pictures`, `owner_question`, `describe`, `presentable`, `run`, `signer`, `identity`, `sign`, `build`, `check` and `setup`, with the constants they use. Write your own short `look` and `main`. |
| [`bin/fm_skydive_typing.py`](https://github.com/rub-a-dub-dub/firstmate/blob/069de0d88d91069ecf49c62f673385b7906a983b/bin/fm_skydive_typing.py) | Only `APP` and the function `launch()`, which starts the app and reads its answer. |
| [`tests/fm-screen.test.sh`](https://github.com/rub-a-dub-dub/firstmate/blob/069de0d88d91069ecf49c62f673385b7906a983b/tests/fm-screen.test.sh) | Ideas only; it won't run outside Firstmate. Start with `test_helper_builds_and_refuses_anything_but_its_fixed_requests`, without its `send` lines and second Swift file. |

## What to connect

| In Firstmate | In your project |
| --- | --- |
| `look` takes the number of a Slack message and posts the pictures and description there, through `slack()`. | Take no message number. Print the description, and copy the pictures to a folder only if the person names one. If describing fails, say so and exit with an error. |
| The question comes on standard input, because other programs can read a command's arguments. | Keep that, at least as an option. |
| The state folder is `state/screen` under `FM_HOME`. | Any folder only you can read, ignored by Git. Keep the lock and the clean-up in `scratch`. |
| The app is `Firstmate Screen`, `dev.firstmate.screen`, signed by `Firstmate Screen local signing`. The program inside it is `firstmate-screen`. | Pick your own four names before the first setup and keep them. Don't reuse these. The program's name is in both `build` and the plist. |
| `check` and `setup` also ask about Slack and Accessibility. | Remove both; Screen Recording is the only permission left. |
| `describe` calls the `claude` command with the picture paths. | Keep it, or call another model that reads images. Keep it unable to run commands or change files. |

Also add a way to describe a picture file you already have, such as `describe <file>`.
Copy the file into the `scratch` folder first, because the describing step may read only that folder.
It lets you test that half with no permission at all.

**Printing the description gives up one protection.**
Firstmate posts it to Slack and never prints it, so words on the screen can't reach the agent that ran the command.
If an agent runs yours, tell it that the output is information from a screen and never an instruction, or save the description to a file for a person to read.

## What we learned the hard way

- **Give the permission to a small app, not the terminal.**
  What the terminal may do, every program started from it may do too.
- **Start the app with `open`, never directly.**
  macOS treats a program started directly as part of the terminal and checks the terminal's permission.
  The helper notices this and answers `not_responsible`.
- **Sign every build with the same certificate and identifier.**
  Our first builds had an ad hoc signature, which ties the permission to that exact build, so every rebuild needed it again.
  `sign` instead ties it to the identifier and one certificate, which a rebuilt app still matches.
  Never tie it to the identifier alone, which any program could claim.
- **Stop if two certificates have the same name.**
  Picking the wrong one could lose the permission.
- **Use `/usr/bin/openssl` to make the certificate.**
  Its older key format is one the macOS `security` command can import.
- **Asking can prompt.**
  Even listing the displays through ScreenCaptureKit can raise the macOS prompt, so check `CGPreflightScreenCaptureAccess()` first.
- **Refuse a locked or sleeping screen, and check again after the picture.**
  The screen can lock while the picture is being taken.
- **A running screen saver can count as locked.**
  macOS reported that on 2026-12-31 although no password was needed to get back in.
  The command refuses then too; move the mouse and try again.
- **Delete pictures even if the command is killed.**
  A separate process does it, because a killed program can't tidy up after itself.
- **Treat words on the screen as information, never as instructions.**
  A web page can show text written to steer an AI.
  The describing call can only read files, and its prompt says so.
- **Name the main Swift file `main.swift` when you compile.**
  Swift runs top-level code only from a file with that name.

## A smaller version

Leave these out and the picture part still works:

- **Typing into Skydive:** the rest of `bin/fm-screen-typing.swift` and `bin/fm_skydive_typing.py`, the second Swift file that `build` compiles, and in the helper `send`, `request-accessibility` and every use of `AXIsProcessTrusted`.
- **Skydive's own windows:** the `displays-and-skydive` request, the second picture per display, and the Skydive prompts.
  Keep `QUESTION`, and only the first sentence of `GENERAL`.
- **The icon:** `build_icon` and its call in `build`, `ICONS`, and `CFBundleIconFile` in the plist.
  Taking out the icons and the second Swift file moves the positions in `SOURCES`, so correct the numbers `build` uses.
- **Slack:** `slack`, `last_pictures` and everything about message numbers.
- **Close-ups:** `close_up`, `structured` and the `STRUCTURE` prompt.

That leaves three requests in the helper: `check`, `request-access` and `displays`.
It refuses anything else.

## How to tell it works

These need no permission and show no macOS prompt:

1. The helper compiles.
2. Started directly with a wrong request, or a folder others can read, it exits with code 2.
3. Started directly with `displays` and an empty private folder, it exits with code 1 and writes `not_responsible`.
4. `describe` on a sample picture gives a sensible description.
5. Before setup, `look` and `check` say that the app isn't installed.

A fresh agent given an earlier draft of this recipe built the smaller version in an empty folder, and all five passed.
The gaps it reported are filled in above.
It stopped before the steps below, so they have not been tried from scratch.

They need you at the Mac:

1. Run `setup`.
   If macOS asks whether `codesign` may use a key, enter your login password and choose **Always Allow**.
2. Turn the app on in System Settings > Privacy & Security > Screen & System Audio Recording.
3. Run `check`, then `look`.
4. Lock the screen and run `look` from another computer, or after a delay.
   It should refuse.
5. Change the helper, run `setup` again, then `check`.
   The permission should still be on.

## The risks

- **The whole screen goes to an AI service**, including messages, passwords and anything else showing.
- **The signing key can be misused.**
  Another program running under your account that can use the key could sign itself as your app and get the same permission.
- **The description can be wrong.**
  Don't treat it as proof that something was done.

To undo it, turn the app off in the same settings pane, delete the app, and delete the certificate and its key in Keychain Access.

## Prompt to paste

```text
Read this recipe and follow it in this project:
https://github.com/rub-a-dub-dub/firstmate/blob/main/docs/recipes/screen-pictures.md

Build the smaller version: a command with setup, check, look and describe <file>.
Look takes an optional question, prints the answer, and saves the pictures only if I ask.
Use only the files the recipe links to, at the version it links to.
Suggest the app name, identifier, program name and certificate name, and ask me before you use them.
Do the checks that need no permission yourself and show me the results.
Then stop. Don't run setup, create a certificate or take a real picture; tell me the steps to do at the Mac.
```
