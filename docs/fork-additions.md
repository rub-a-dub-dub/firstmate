# What this fork adds

This is a fork of [Firstmate](https://github.com/kunchenguid/firstmate) by [kunchenguid](https://github.com/kunchenguid), who made the project and deserves the credit for it.
Firstmate lets you talk to one AI agent that hands work to a crew of other agents; the [README](../README.md) explains it.
This page covers what this copy adds: ways to reach Firstmate from Slack, see your Mac's screen from there, and work with OpenAI's Skydive, an app that operates a Mac for you.
It also adds checks that wake Firstmate when something needs attention.

It is shared as is, under the same [MIT license](../LICENSE), with no promise of support, fixes or updates.
Please don't take problems with these additions to the original project.

| Addition | What it does | What it needs |
| --- | --- | --- |
| [Slack direct message](#slack-direct-message) | Talk to Firstmate from Slack, with reply buttons and a live status page | A Mac and your own Slack app |
| [Screen pictures and questions](#screen-pictures-and-questions) | Ask what is on your Mac's screen | The Slack setup and macOS 14 or later |
| [Skydive watch](#skydive-watch) | Get a message when Skydive stops or asks you something | The Slack setup and Skydive; the screen picture setup for questions |
| [Typing with `!skydive`](#typing-with-skydive) | Send text to Skydive from Slack | The screen picture setup and Skydive |
| [Regular checks](#regular-checks) | Hear about failed tests, repeated fixes and app updates | The GitHub command line tool, or Homebrew for app updates |

All five are off until you turn them on.

## Before you start

- **You need a Mac**, except for the regular checks.
  The Slack part keeps its passwords in the macOS Keychain, and the screen and Skydive parts use macOS features.
- **You need your own Slack app**, except for the regular checks.
  There is no shared one to install, so you need a workspace where you are allowed to create an app.
- **Your Slack account becomes a way in.**
  Firstmate treats a message from your account like something you typed at its terminal, including "merge it".
  Protect that account with two-factor sign-in.

Get this copy, not the original, and start your agent in it:

```sh
git clone https://github.com/rub-a-dub-dub/firstmate && cd firstmate && claude
```

The [README](../README.md#start) lists the other agents you can use and what they need.
Run the commands below from that `firstmate` folder, in your own terminal window on the Mac.

## Slack direct message

**What it does.**
You send a direct message to a Slack bot, and the Firstmate session running on your Mac reads it and answers in the thread.

- **Messages:** write in plain language, attach images, or use a command such as `!bearings` for a status report.
  `!help` explains the commands.
- **Buttons:** when Firstmate suggests an exact reply, such as `merge 66`, it can add a button that sends those words for you.
- **Canvas:** a **Firstmate** tab in the same conversation shows what is running, what needs you, what finished and what is next.
  It appears on its own once Slack is on.

**What you need.**
Python 3 on the Mac, a Slack app of your own, and a running Firstmate session.
It works only in your main Firstmate folder, not in a second mate's.

**How to turn it on.**

1. Create a Slack app and give it the settings and permissions in steps 1 to 3 of the [Slack bridge reference](configuration.md#slack-bridge).
   Install it in your workspace.
   Keep its two tokens and your own Slack member ID at hand.
2. Run `bin/fm-slack.sh pair`.
   Enter the member ID and the tokens, send the bot the code it shows you within two minutes, then type `pair` to confirm.
3. Run `bin/fm-slack.sh enable` and type `enable` to confirm.
4. Run `bin/fm-slack.sh status`.
   It should say the bridge is enabled and the listener is running and connected.
5. Send the bot `!help`.

To turn it off, run `bin/fm-slack.sh disable`.

**What to watch out for.**

- Anyone who can send messages as you in Slack can give Firstmate instructions and approvals.
- Your messages, Firstmate's answers and the canvas are stored in Slack, where your workspace's own rules apply.
- The Mac must be awake and online.
  Messages sent while it was asleep are not run later; the bot asks you to send them again.
- Saved messages and images on the Mac are deleted after 30 days while the bridge is on.

Reference: [Slack bridge](configuration.md#slack-bridge), and [status and canvas](configuration.md#bridge-status-and-delivery).

## Screen pictures and questions

**What it does.**
Ask the bot "what's on my screen?" and it replies with a picture of each display and a short description.
You can also ask something specific, such as "do you see a 4, and where?", and follow up on the last picture.

**What you need.**
The Slack setup above, macOS 14 or later, Apple's Command Line Tools (`xcode-select --install`), and Claude Code installed and signed in, because a separate Claude call reads the picture.

**How to turn it on.**

1. Check that your Slack app has the `files:write` permission.
   If you add it now, reinstall the app in your workspace.
2. Run `bin/fm-screen.sh setup` at the Mac.
   It builds a small app called **Firstmate Screen**.
   If macOS asks whether `codesign` may use a key, enter your login password and choose **Always Allow**.
3. In System Settings > Privacy & Security > Screen & System Audio Recording, turn on **Firstmate Screen**.
4. Run `bin/fm-screen.sh check`.
   It names anything still missing.
5. Ask the bot what is on your screen.

If Firstmate doesn't know how, tell it to read "Screen pictures" in `docs/configuration.md`.

**What to watch out for.**

- **The whole screen is sent**, including anything private on it.
  It goes to Slack and to Claude.
- The pictures stay in Slack until you or your workspace's rules delete them.
  The copies on the Mac are deleted right away.
- It doesn't work while the screen is locked or asleep.
- The description is an AI's reading of a picture, so it can be wrong.
- Another program running under your Mac account could misuse the signing key that setup creates to get the same permissions.

To turn it off, switch off **Firstmate Screen** in the same settings pane.

Reference: [Screen pictures](configuration.md#screen-pictures).

To build this into your own project without the rest of Firstmate, give your agent the [screen pictures recipe](recipes/screen-pictures.md).

## Skydive watch

**What it does.**
Tell the bot "watch Skydive" and it keeps one status message up to date in that thread.
When Skydive stops or quits, Firstmate replies there, with a screen picture and description if you set those up.

With screen pictures set up, it also notices when Skydive is waiting for your answer.
Every five minutes during a job, it takes a picture and has Claude read it.
If Skydive is asking something, you get the question and the picture in the thread, and no more pictures are taken until you answer with `!skydive` or press **I answered it, keep checking**.
If not, nothing is posted and the picture is deleted.
After four pictures it asks "Still working. Keep checking?", and only goes on if you say yes.

**What you need.**
The Slack setup above, Skydive, and Apple's Command Line Tools.
The watch itself needs no extra permission.

**How to turn it on.**
There is nothing to switch on: ask in the Slack message.
If Firstmate doesn't know how, tell it to read "Skydive watch" in `docs/configuration.md`.
To stop early, ask it to stop watching or run `bin/fm-skydive.sh stop`.

**What to watch out for.**

- **During a job longer than five minutes, or as soon as Skydive clicks [Question](#typing-with-skydive), pictures of your whole screen go to Claude**, including anything private on it, without you asking for each one.
  During the job, a picture goes to Slack only when Skydive is asking something or has clicked Question.
  There is no separate switch: to avoid this, stop the watch, or turn off **Firstmate Screen** as described above, which also ends the other screen pictures.
- Unless Skydive clicks Question, a question can be up to five minutes old before you hear of it, and a misread picture can miss one.
- To answer Skydive from Slack, use [`!skydive`](#typing-with-skydive).
  An ordinary reply goes to Firstmate instead.
- If you answer at the Mac, press **I answered it, keep checking** in Slack.
  Firstmate usually can't see that answer, so without the button it may take no more pictures of that job; you still hear when it stops.
  If you answer while a picture is being read, you may still get that question once.
- It judges a stop by Skydive's windows, so a slow page or a pause can look like a stop.
- "Stopped" does not mean the job was done.
  Check the result yourself.
- A watch ends after four hours, or once a job still running then has finished.
- The picture sent at the end shows your whole screen, as described above.

Reference: [Skydive watch](configuration.md#skydive-watch).

## Typing with `!skydive`

> **Anyone who gets into your Slack account can approve things as you.**
> Skydive gets the words as if you had typed them at the Mac, with no sign that they came from Slack.
> That includes "yes, send the payment".
> Leave this off unless you accept that risk.

**What it does.**
Send the bot `!skydive` followed by your text, and it types that text into Skydive's box and presses Return once.
Your words go in exactly as written; no AI reads or changes them first.
A message that starts a new job gets one fixed line at the end: "When you're done, click Done in the Firstmate window. If you have a question for me, click Question there instead."
That small window stays on top while the job runs, and a click there makes Firstmate look at once and post what it sees in the thread.
A click is never an answer or an approval.
If Skydive stops without clicking either, the bot tells you that it stopped without saying it was done, with a **Continue** button.
Pressing that sends Skydive the word "continue" as if you had typed it; nothing is sent unless you press it.
The line is left out, and the bot tells you so, when your message says not to use the computer, not to click, or to do nothing on the Mac.
The bot then says whether they were sent and starts a [watch](#skydive-watch) in that thread.
When Skydive has paused because much of its usage allowance is gone, `!skydive-continue` presses its Continue button once.

**What you need.**
The Slack and screen picture setups above, and Skydive running on the same Mac.

**How to turn it on.**

1. Run `touch config/skydive-typing`.
2. Run `bin/fm-screen.sh setup` at the Mac.
3. In System Settings > Privacy & Security > Accessibility, turn on **Firstmate Screen**.
4. Run `bin/fm-screen.sh check`.
5. Try something harmless, such as `!skydive What is 2+2?`

To turn it off, run `rm config/skydive-typing`.
It stops at once.
If you no longer want the permission, also switch off **Firstmate Screen** under Privacy & Security > Accessibility.

**What to watch out for.**

- Accessibility is a strong permission: it lets the Firstmate Screen app control other apps.
- Nothing is sent while the Mac is locked.
- If Skydive's box already holds other text, the bot shows you that text in Slack and asks whether to replace it and send yours, or leave it.
  It never clears that text without your yes.
- While Skydive is working, your text goes into the job it is doing, and a watch already on that job stays in its own thread.
- Lists go through with their numbers and bullets, and bold and italics as plain words.
  Code, quotes, crossed-out text, emoji and mentions are refused, and the bot says which one it found.
- If the bot can't confirm a send, look at Skydive before you try again, or it may get the same request twice.
- Skydive may blink and come to the front while the text goes in.
- **Continue** sends once for each stop, and not after you sent something newer, after a newer stop, or once Skydive is working again.
  If the bot says "Not sent to Skydive", you can press it again.
  If Skydive looks paused for usage, there is no button, and the bot names the command to send instead.
  Look at the picture first: "continue" can also answer a question that Skydive has on the screen.
- Only set phrases such as "do not use the computer" leave the button line out, so an unusual wording can be missed.
- If you installed **Firstmate Screen** before it had the buttons, run `bin/fm-screen.sh setup` again, or messages go without that line.

Reference: [What `!skydive` promises](skydive-promises.md) and [Typing into Skydive](configuration.md#typing-into-skydive).

## Regular checks

**What they do.**
Each one looks at something regularly and wakes Firstmate only when it needs attention.
None of them fixes or updates anything.

| Check | Wakes Firstmate when | Settings |
| --- | --- | --- |
| Nightly tests and main branch | A watched GitHub run fails, or a nightly run doesn't happen | [`config/ci-watch.json`](configuration.md#ci-run-watch-configci-watchjson) |
| Repeated rework | A worker keeps fixing the same pull request, so it may need a stronger model | [`config/rework-watch.json`](configuration.md#rework-watch-configrework-watchjson) |
| App updates | An app installed with Homebrew has a new version | [`config/watched-tools.json`](configuration.md#watched-tool-updates-configwatched-toolsjson) |

**How to turn them on.**
Write the settings file for the check you want; each link has an example.
Then run `bin/fm-ci-watch.sh arm`, `bin/fm-rework-watch.sh arm` or `bin/fm-tool-update-check.sh arm`.
To turn one off, run the same command with `disarm`.

**What to watch out for.**

- They run only while Firstmate is running.
- The settings stay on your computer and are not part of the repository.
- The GitHub checks use the account that `gh` is signed in to.
