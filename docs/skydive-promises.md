# What `!skydive` promises

This page lists what `!skydive` and `!skydive-continue` promise, and the checks that prove each promise.
[Typing into Skydive](configuration.md#typing-into-skydive) explains how they work and how to set them up.

## Promises with a test

A name that starts with `test_` is a test in `tests/fm-screen.test.sh`.
A name that starts with `engine:` is a named part of that file's `test_typing_engine_against_a_scripted_box_and_a_throwaway_window`.
A name that starts with `listener:` is a named part of `tests/fm-slack-listener.test.sh`.

| Id | Promise | Proved by |
| --- | --- | --- |
| `only-you` | Only a new, unedited message from the paired owner's own Slack account, or that owner's own click on Continue under the news that Skydive stopped, can start a send or a press; another person, an app, a suggested reply or a slash command can't. | `listener: only the owner's own new message is typed`, `listener: only the owner's own click on Continue counts, and no session sees it`, `listener: only the owner's own new message presses Continue`, `listener: no suggested reply or slash command can start one` |
| `off-means-off` | Nothing is typed or pressed while typing into Skydive is switched off. | `listener: nothing is typed while switched off`, `listener: nothing is sent by Continue while switched off`, `listener: nothing is pressed while switched off` |
| `exact-words` | Skydive gets the exact words, with the numbers and bullets of Slack's lists and without its bold and italics, or the message is refused; a click on Continue stands for the one word "continue". | `listener: the exact words go once`, `listener: lists, bold and italics leave the same words`, `listener: one click on Continue sends that word once`, `listener: words that can't be recovered are refused`, `engine: a change before Return stops the send` |
| `one-line` | One fixed line, at the end of a message that starts a new job, is the only thing ever added. | `test_new_job_ends_with_the_line_only_when_its_window_is_ready`, `engine: the line is part of the checked text, and only of a new job` |
| `once` | One message is sent at most once, even if Slack delivers it twice or Firstmate restarts, and Continue sends at most once for each stop. | `engine: one Return, after every key arrives`, `listener: a message delivered twice is typed once`, `listener: a restart never sends again`, `listener: one click on Continue sends that word once`, `listener: a late click on Continue sends nothing`, `listener: a restart never repeats Continue` |
| `unclear-is-said` | When the result is unclear, the reply says so, and nothing is tried again. | `listener: an unclear result is reported as unclear`, `listener: an unclear press is reported and not repeated`, `engine: an unclear result is left alone`, `test_send_makes_one_private_attempt_and_reports_only_what_is_known` |
| `box-text-stays` | Text that someone else left in Skydive's box is never cleared without the owner's click on "Replace it and send mine", and then only if it is still the text that was shown. | `engine: other text in the box stays`, `engine: text that is not ours is never cleared`, `engine: only the agreed text is cleared`, `listener: one yes sends the saved words once`, `listener: without a yes for that exact text nothing is replaced`, `listener: only the owner's click counts`, `listener: a restart never replaces again` |
| `box-text-private` | That text goes to the owner's Slack thread and is not saved on the Mac. | `listener: text in the box is shown once and not saved`, `test_other_text_is_handed_back_and_replaced_only_by_its_fingerprint` |
| `locked` | Nothing is typed while the Mac is locked. | `engine: nothing is touched while locked` |
| `password-box` | While another app has a password box active, Skydive is not brought forward, and nothing is sent unless keys already reach Skydive's box. | `engine: a password box elsewhere` |
| `keys-arrive` | Return is pressed only after a check that keys reach Skydive's box. | `engine: no Return unless keys reach the box`, `test_real_box_code_against_a_floating_panel_of_its_own` |
| `right-continue` | `!skydive-continue` presses one button once, and only when Skydive's panel says that it paused for usage. | `engine: Continue is pressed once, only on a usage pause`, `test_continue_is_pressed_only_on_a_paused_stand_in`, `listener: Continue is one press, with no words` |
| `click-is-not-an-answer` | A click on Done or Question never counts as an answer, and types and presses nothing. | `test_a_click_is_not_an_answer_and_does_nothing_in_skydive` |
| `window-takes-no-keys` | The window with Done and Question never takes the keyboard. | `test_buttons_window_never_takes_the_keyboard` |
| `no-session` | No Firstmate session is woken by the message or the click on Continue, or can read the words; only the separate screen check gets them, after Skydive stops. | `listener: no session is woken`, `listener: only the owner's own click on Continue counts, and no session sees it`, `listener: no session can read the words`, `test_look_during_a_job_does_not_get_the_words_that_were_sent`, `test_stopped_skydive_is_checked_against_the_message_that_was_sent` |

`test_real_box_code_against_a_floating_panel_of_its_own` and `test_buttons_window_never_takes_the_keyboard` show a small window, so they skip themselves unless `CI` or `FM_TEST_PANEL=1` is set.
The first also skips while the Mac is locked, and the second when there is no display.

## Promises that only a live try covers

The tests never touch the real Skydive, so no test proves these:

- Every key goes to Skydive's own process, never to the app in front.
- Nothing is typed or pressed unless exactly one Skydive is running and it is signed by OpenAI.
- macOS's own answers, that the Mac is locked or that a password box is active, are read correctly.
- The real Skydive still has the box, menu items and Continue button that the code looks for.

## See which promises were checked

On the Mac, from the repository root, run:

```sh
python3 -I -B bin/fm-skydive-promises.py
```

It runs the tests above and prints `kept`, `broken` or `NOT RUN` for each promise.
A skipped test shows as `NOT RUN`, never as `kept`.
With `FM_TEST_PANEL=1` in front, the two window tests run too, and take the keyboard for a few seconds.

`eng.yaml` lets the owner's private `eng` tool make the same check.
It is advice only: no CI job runs it, nothing waits for it, and the ordinary tests don't need it.
`eng` passes no such setting on, so there the promises with a window test always show as not run.
Changing a promise's row changes its digest, so `eng.yaml` then needs an update and a new review.
