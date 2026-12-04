# ANSI art in posts, mail and Wall greetings

Feature switch `ansiart` (etc/features.example). Off: nothing changes, and a block
shows as the text it is.

## Format (lib/ansiart.py)

The art sits in the message body as plain text, so it travels through the queue,
bbs-publish, Postfix, Maildir, the post history and edit-post without new files:

    [ANSI 32x4]
    |12|16 ▄▄▄  |14Hi!
    ... exactly 4 rows ...
    [/ANSI]

- Width 1-79, height 1-22 (Wall 1-6). At most 8000 bytes for the block.
- Every row starts at fg 7, bg 0. `|00`-`|15` set the foreground, `|16`-`|23` the
  background (the pipe codes pipe_colours reads), `||` is a `|`.
- Only the 223 printable CP437 glyphs: one column each, through the CP437 proxy,
  exportable to .ans (`ansiart.py --to-ans`, `--from-ans`).
- No ESC is stored. The renderer builds every escape itself (SGR 0, 1, 30-37, 40-47),
  ends every row with ESC[0m and cuts it at the window width.
- A block that breaks a rule is not art: it shows as plain text.
- One block per message, after the text.

## Where it is used (lib/menu.sh)

- `show_body`: show_post and wall_entry. Only a body with a `[ANSI WxH]` line runs
  Python; every other message goes the old way (safe, wrap_text, pipe_colours).
- `art_compose`/`art_menu`: compose (not in echo areas) and mail_send (local mail,
  not netmail): text in fse (`--allow-empty --art`: ^T saves it and opens the art
  editor at once, exit 3), then S/A/E/P/Q. Mail text stays at
  8192 bytes; with art 16000 in all.
- `edit_post`: E edits text (`fse --text`) and art again (`ansiart.py --split`).
- `wall_write`: T or A; bbs-publish `handle_wall` checks an art greeting with
  `ansiart.py --wall` (one text line of 140 characters, a block of 79 x 6, 4096 bytes)
  and writes the block anew.
- `art_export` (G in post_actions and mail_actions): the block as .ans (CP437, SAUCE
  with subject and author) through an `export=ans` xfer ticket, like the mail export;
  `xfer_snap_offer` is the shared link/wait/tidy step. web/x.cgi serves it as
  art-DATE.ans to the ticket's owner only.
- Quotes (quote_lines, fse.quote), reply notices and mail export show the block as
  `[ANSI art]` or as plain glyphs. Echomail and netmail never get art from the menu.

## Editor (lib/ansiedit.py)

Keys work in plain terminals (no Ctrl-digits; ^A ^B ^S left alone): Ctrl-F + 0-F
foreground, Ctrl-K + 0-7 background, Ctrl-T block mode on/off (1-0 then draw the
blocks `░▒▓█▀▄▌▐■·` until Ctrl-T again; F1-F10 always draw them),
Ctrl-Y erases a row, Ctrl-Z saves, Ctrl-C or Esc: Save, Preview, Abort, Continue.
The terminal loop is fse.session(). A canvas is at most 79 x 22 cells; the process
lives only while editing.

ANetDRAW was looked at (2026-12): a C door with no ARMv6 build and no licence file.
It could come later as an optional door; the built-in editor does not need it.
