# Design

How the Mac app looks and behaves. The Human Interface Guidelines decide
whatever is not written here.

## Window

One window, one video view that lives as long as the window.

- `NSSplitViewController`: the channel list (260-380 pt, 300 by default) and
  the stage (at least 500). Default 1280x800, minimum 800x500.
- The stage shows Watch, Guide or Library.
- Watch: the picture is as large as its shape allows. This channel's schedule
  takes what is left, below the picture (from 120 pt) or beside it (from
  260 pt). Without a schedule, or without room for one, the picture has the
  whole stage and stands in the middle.
- Sidebar hidden, or full screen: the picture fills the window and the title
  bar fades with the controls.
- Guide and Library: the picture shrinks to a 320 pt tile at the bottom
  right. A click returns to Watch.
- The title is what is on, or the place when nothing is, never the name of
  the app.
- Without a source, Watch, Guide and Library are disabled.

## Player

- One control bar over the picture, at most 720 pt wide. Slots never move: a
  button that makes no sense now is disabled, not hidden.
- Controls appear with the pointer, leave after 2.5 s, and stay while paused,
  or over, hovered, in a menu or with VoiceOver. A menu command that changes
  the sound or the position shows them too.
- Dragging the picture moves the window, a right click has the menu of what is
  on.
- Unmuting at volume zero goes back to the last volume that could be heard.
- The scrubber spans the programme when there is a guide, otherwise the
  buffered or recorded length.
- Changing channel shows a banner at once and tunes 200 ms after the last
  key, so holding a key never opens connections on the way.
- Digits enter a channel number, taken on Return or after 1.5 s.
- Trouble is shown inside the picture, never in an alert: a spinner after
  2 s, "Reconnecting" after 10 s, one line with a retry button when it is
  over. No text ever contains an address.

| Key | Action |
|---|---|
| Space | play, pause |
| Up, Down, Page Up, Page Down | channel |
| Delete | last channel |
| Left, Right | 10 s back, forward |
| M, F, P | mute, full screen, picture in picture |
| Cmd-Up, Cmd-Down | volume |

Letters go by key code, so a Japanese input method does not swallow them.

## Channel list

- The group button and a magnifier stand in one row on top of the list, not in
  the toolbar, and leave with it. A search goes through every group, so its
  field takes the whole row until Esc or until it is left empty. The list then
  stands where it stood before, unless something else was chosen.
- Rows of 52 pt: logo, name, current programme, progress, number. Text starts
  at the same x with or without a logo, and the number has its own column.
- A click or an arrow key tunes. Favorite is Cmd-D or the context menu.
- A programme that a search finds before its time shows its details, because
  its channel shows something else until then.
- One timer a minute refreshes the rows on screen, nothing else.

## Guide

Time runs down and channels are columns, as in Japanese newspapers and
recorders. The broadcast day starts at 04:00 Tokyo time.

- It opens on now and on the channel that is on, and comes back to them later
  unless somebody had scrolled to another time. Another group starts at its
  first channel, or at the one that is on when that would be out of sight.
- Column 160 pt, hour 180 pt (120 and 240 by zoom), axis 48 pt.
- The genre is a 3 pt strip and a pale fill. News, information and unknown
  stay neutral.
- A red line marks now. Past programmes are dimmed unless the provider keeps
  them.
- Cells are recycled layers. Text is drawn off the main thread.

## Schedule and library

- A click in the schedule plays what the provider keeps and shows the details
  of everything else. What is on moves to the top when the programme before
  stood there.
- A series opens at the episode to go on with.

## Adding a source

One field. An address, a login message or a dropped file goes in, and the app
finds out what it is. A name and a password are asked only when the server
wants them. Channels show up while the list is still loading. A file is looked
at before it is added. One check runs at a time: typing stops it, and whatever is
dropped or opened later replaces it.

## Languages

Japanese, English and Simplified Chinese.

Names and titles go through `Typeface`: macOS draws kanji in the letterforms
of whichever language ranks first in System Settings, and Japanese programmes
should look Japanese on every Mac.
