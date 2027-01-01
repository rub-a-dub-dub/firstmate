# !skydive through the real listener, local Slack emulator

Real `bin/fm-slack-listen.py` process over TLS and Socket Mode; real reply posting. Synthetic messages and tokens. The Firstmate Screen app was a recorder, so nothing was typed into the real Skydive.

## Before (7d9c2d19)

### report: numbered steps with nested bullets

Slack text:
```text
!skydive Please do this:
1. Open the billing page
2. Check these:
    ◦ the date
    ◦ the total
3. Tell me what you see

```
Words handed to the typing app:
```text
(nothing)
```
Bot reply: Not sent to Skydive: Slack changed its formatting or an emoji, so I can't tell exactly what you typed. Send it as plain text.

## After (f54171ea)

### report: numbered steps with nested bullets

Slack text:
```text
!skydive Please do this:
1. Open the billing page
2. Check these:
    ◦ the date
    ◦ the total
3. Tell me what you see

```
Words handed to the typing app:
```text
Please do this:
1. Open the billing page
2. Check these:
    ◦ the date
    ◦ the total
3. Tell me what you see
```
Bot reply: Sent to Skydive.

### list: flat bullets then closing text

Slack text:
```text
!skydive Look for:
• red car
• blue car
Then stop.
```
Words handed to the typing app:
```text
Look for:
• red car
• blue car

Then stop.
```
Bot reply: Sent to Skydive.

### list: 12 numbered items keep their numbers

Slack text:
```text
!skydive Go
1. step 1
2. step 2
3. step 3
4. step 4
5. step 5
6. step 6
7. step 7
8. step 8
9. step 9
10. step 10
11. step 11
12. step 12
```
Words handed to the typing app:
```text
Go
1. step 1
2. step 2
3. step 3
4. step 4
5. step 5
6. step 6
7. step 7
8. step 8
9. step 9
10. step 10
11. step 11
12. step 12
```
Bot reply: Sent to Skydive.

### style: bold and italics in a sentence

Slack text:
```text
!skydive Open *Settings* and _do not_ press *_Delete_*
```
Words handed to the typing app:
```text
Open Settings and do not press Delete
```
Bot reply: Sent to Skydive.

### style: bold and italics inside list items, with a link

Slack text:
```text
!skydive Do:
1. *Open* <https://x.test/a?b=1&amp;c=2>
2. _Save_ it
```
Words handed to the typing app:
```text
Do:
1. Open https://x.test/a?b=1&c=2
2. Save it
```
Bot reply: Sent to Skydive.

### style: typed asterisks and underscores stay

Slack text:
```text
!skydive run 2*3*4 on my_file_name
```
Words handed to the typing app:
```text
run 2*3*4 on my_file_name
```
Bot reply: Sent to Skydive.

### break: bold with a space before an inner line break

Slack text:
```text
!skydive *x: *
*go*
```
Words handed to the typing app:
```text
x: 
go
```
Bot reply: Sent to Skydive.

### break: the same, with a list after it

Slack text:
```text
!skydive *x: *
*go*
• a
```
Words handed to the typing app:
```text
x: 
go
• a
```
Bot reply: Sent to Skydive.

### break: bold ending in space and break, then plain

Slack text:
```text
!skydive *x: *
go
```
Words handed to the typing app:
```text
x: 
go
```
Bot reply: Sent to Skydive.

### named: person mention

Slack text:
```text
!skydive ask <@U777>
```
Words handed to the typing app:
```text
(nothing)
```
Bot reply: Not sent to Skydive: it mentions a person or channel, and Slack doesn't say how you typed that. Write the name without the mention.

### named: channel mention inside a list

Slack text:
```text
!skydive x
• <#C777|general>
```
Words handed to the typing app:
```text
(nothing)
```
Bot reply: Not sent to Skydive: it mentions a person or channel, and Slack doesn't say how you typed that. Write the name without the mention.

### named: emoji

Slack text:
```text
!skydive go :tada:
```
Words handed to the typing app:
```text
(nothing)
```
Bot reply: Not sent to Skydive: it has an emoji. Take it out.

### named: code style

Slack text:
```text
!skydive run `ls`
```
Words handed to the typing app:
```text
(nothing)
```
Bot reply: Not sent to Skydive: it has text in code style. Send that part as plain text.

### named: code block

Slack text:
```text
!skydive run
'''ls'''
```
Words handed to the typing app:
```text
(nothing)
```
Bot reply: Not sent to Skydive: it has a code block. Send that part as plain text.

### named: quote

Slack text:
```text
!skydive a
&gt; b
```
Words handed to the typing app:
```text
(nothing)
```
Bot reply: Not sent to Skydive: it has a quote. Send that part as plain text.

### named: crossed-out text

Slack text:
```text
!skydive ~no~ yes
```
Words handed to the typing app:
```text
(nothing)
```
Bot reply: Not sent to Skydive: it has crossed-out text. Take it out, or send it as plain text.

### named: renamed link

Slack text:
```text
!skydive open <https://x.test/|this page>
```
Words handed to the typing app:
```text
(nothing)
```
Bot reply: Not sent to Skydive: it has a link whose text is different from its address. Send the address itself.

### named: command inside the list

Slack text:
```text
!skydive a
• b
```
Words handed to the typing app:
```text
(nothing)
```
Bot reply: Not sent to Skydive: !skydive is inside a list. Put it on a line of its own, before the list.

### guard: the two copies differ by one word

Slack text:
```text
!skydive x
1. do not pay
2. stop
```
Words handed to the typing app:
```text
(nothing)
```
Bot reply: Not sent to Skydive: Slack changed its formatting or an emoji, so I can't tell exactly what you typed. Send it as plain text.

### guard: one list item missing from one copy

Slack text:
```text
!skydive x
• a
• b
```
Words handed to the typing app:
```text
(nothing)
```
Bot reply: Not sent to Skydive: Slack changed its formatting or an emoji, so I can't tell exactly what you typed. Send it as plain text.

### guard: a typed asterisk that only one copy has

Slack text:
```text
!skydive 2*3
```
Words handed to the typing app:
```text
(nothing)
```
Bot reply: Not sent to Skydive: Slack changed its formatting or an emoji, so I can't tell exactly what you typed. Send it as plain text.

### guard: words joined in one copy

Slack text:
```text
!skydive x
• now here
```
Words handed to the typing app:
```text
(nothing)
```
Bot reply: Not sent to Skydive: Slack changed its formatting or an emoji, so I can't tell exactly what you typed. Send it as plain text.
