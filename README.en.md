# OBS Quotes: save chat quotes to a CSV file

[繁體中文](README.md)｜English

When a viewer types `!quote something` in Twitch chat, OBS Quotes:

- saves the time, who sent it, and the text to a CSV file you can open in Excel
- creates a clip titled with the quote
- replies in chat with the clip link

You only need OBS, and OBS Quotes starts whenever OBS does.

If you used the old plugin, [Streamlabs-Chatbot-QuotesToCSV](https://github.com/1eft0ver/Streamlabs-Chatbot-QuotesToCSV), this is the new version. **You no longer need Streamlabs Chatbot**, there are no tokens to copy, and you can keep using your old CSV.

Once you have a year of quotes, you can open a room at [quotes.etha.network](https://quotes.etha.network) and upload your `quotes.csv`. You and your viewers can look back on the year there and vote for the best quote. The site is in Traditional Chinese.

## What you need

- Windows 10 or 11.
- [OBS Studio](https://obsproject.com/) 30.2 or later, tested with 30.2.3 and 33.0.3. Your version is shown at the top of the OBS window.

It doesn't work with OBS on Mac or Linux, or with Streamlabs Desktop.

You don't need to install Python or anything else. The Scripts window has a **Python Settings** tab, but that's for other scripts, so leave it empty.

## Install

### 1. Download

Get `quotes-to-csv.lua` from [Releases](https://github.com/1eft0ver/obs-quotes/releases/latest). Put it in a folder you won't move or delete, such as a new folder in Documents. Don't leave it in Downloads.

### 2. Open the Scripts window in OBS

Choose **Tools → Scripts**.

![The Tools menu in OBS, with Scripts marked](docs/menu-en.png)

### 3. Add the script and connect

Press **+** at the bottom left and choose the file. Click `quotes-to-csv.lua` in the list to show its settings on the right, then press **Connect Twitch account**.

![The Scripts window, with the + button and Connect Twitch account marked](docs/scripts-en.png)

### 4. Authorize in your browser

A small window with a code opens, together with a Twitch page:

![The window that waits for Twitch, showing a code](docs/connect-en.png)

1. If the page asks for a code first, check that it matches the small window, then press the button below it.
2. On the next page, check that the app is "OBS Quotes" and the code still matches, then press **Authorize**.

![Twitch's authorization page with the Authorize button marked. The code is hidden](docs/authorize.png)

*Twitch shows this page in your own language; this picture is in Chinese. The purple button is Authorize. The buttons in the small window follow your Windows language.*

The small window closes by itself, and a message says you're connected.

### 5. Check that it works

The Scripts window updates by itself. When it says "Twitch connected", you're done. While you're offline it also says that quotes aren't being saved, which is normal.

Go live and type `!quote test` in your chat, and `quotes.csv` appears in Documents. To try it without going live, turn on **Save quotes while not live** temporarily.

### 6. Add it to your other scene collections

OBS stores scripts with each **scene collection**, so nothing is recorded while you use a collection that doesn't have this script. You don't need to add it to every scene, and switching scenes makes no difference.

Open the **Scene Collection** menu. Your collections are listed at the bottom, with a check mark next to the current one. If there's only one, you're done.

![The Scene Collection menu in OBS, with the list of collections marked](docs/collections-en.png)

If there are more, do this for each of the others:

1. Click it in this menu to switch to it.
2. Choose **Tools → Scripts**, press **+** and pick the same `quotes-to-csv.lua`.
3. Settings are stored separately too, so if you changed the CSV file, the command or anything else, make the same changes here. You don't need to connect Twitch again.

Any you missed are listed in orange on the settings page:

![The status at the top of the settings page, with the line about missing collections marked](docs/missing-en.png)

When you make a new collection later, **Duplicate** brings the script and its settings along. With **New**, you have to add the script again.

## Moving from Streamlabs Chatbot

1. **Turn off the old plugin**, or every quote is saved and clipped twice.
2. Choose your old CSV under **CSV file**. If Windows asks whether to replace it, answer Yes. Nothing is erased, and new quotes go at the end. Once you've chosen it, you'll see how many quotes are in it.
   - OBS can't save to `C:\quotes.csv`, the old plugin's default location. If your file is there, you'll also be asked [whether to copy it to Documents](#where-to-keep-the-csv). Press Yes.
   - OBS Quotes [backs up](#csv-backups) the original first, then repairs problems left by older versions of the plugin: a missing Clip column, a missing header row, or a first quote that was treated as the header. No quotes are lost.
3. You don't need the access token you pasted into the old plugin anymore. You can disconnect Twitch Token Generator in [Twitch's connection settings](https://www.twitch.tv/settings/connections).

| Old plugin setting | Here |
|---|---|
| Path to CSV File | CSV file |
| Command Name | Command. It starts as `!quote`, so enter your old command if you want to keep it |
| Custom Message | Reply in chat → Message. `{quote}` and the others still work |
| Enable Clip Creation, Clip Duration | Create clips → Length |
| Twitch Access Token, Client ID | Not needed. Just press **Connect Twitch account** |

## Does the Twitch connection expire?

You can usually forget about it, because it renews itself. You only need to do something in these cases:

| When | What happens | What to do |
|---|---|---|
| You haven't opened OBS for more than 30 days, changed your Twitch password, or removed the connection on Twitch | The next time you open OBS, a message says "Twitch access has expired" | Press Yes, then press **Authorize** in your browser |
| It expires while you're live | Nothing pops up in the middle of your stream. Quotes are still saved, but there are no clips or replies | Go to **Tools → Scripts** and press **Connect Twitch account**, or wait for the message the next time you open OBS |
| You want to use another account | | Press **Use a different Twitch account** |
| You don't want to be connected anymore | There are no clips or replies. To keep saving quotes, enter your channel under **Channel URL or username** | Press **Disconnect Twitch** |

![The message when access has expired. Yes reconnects, No only saves quotes and doesn't ask again, and Cancel asks again the next time you open OBS](docs/expired-en.png)

*The buttons follow your Windows language. In this picture they are Yes, No and Cancel, from left to right.*

OBS Quotes only asks for three permissions: reading chat, sending messages from your account, and creating clips. The authorization is encrypted and kept on your computer. It isn't in OBS's scene collection files or logs, so you can share those without giving it away. On a new computer, you'll need to connect again.

## Settings

![The whole settings page](docs/settings-en.png)

Changes take effect right away. You don't need to press Enter or reload the script. The page updates itself too, so you won't normally need **Refresh this page** at the bottom.

| Setting | What it does |
|---|---|
| Channel URL or username | You can usually leave it empty to record the account you connected. Fill it in only if you want to keep quote recording separate from the account you stream with, or to record and clip quotes for someone else's channel. See [What to enter for the channel](#what-to-enter-for-the-channel) |
| Command | `!quote` by default. Works in upper or lower case, with or without a space after it |
| CSV file | `quotes.csv` in Documents by default. The number of quotes in it is shown below. Before you move it, see [Where to keep the CSV](#where-to-keep-the-csv). It's [backed up](#csv-backups) before anything is written |
| Cooldown | 0 by default, so every quote is saved. If you enter 30, anything sent in the 30 seconds after a saved quote is ignored, with no clip or reply. Useful when people spam the command |
| Save quotes while not live | Off by default, so the command does nothing while you're offline. When on, quotes are always saved, but there are no clips while you're offline. If Twitch isn't connected, you only count as live while this OBS is streaming |
| Who can use the command | Everyone by default. If you uncheck a role, the command does nothing for those people. For example, uncheck **Regular viewers** and only subscribers, VIPs, moderators and you can use it. If someone has more than one role, one checked role is enough |
| Create clips | 5 to 60 seconds, 60 by default. Clips are shorter just after the stream starts, and there are none in the first 15 seconds. If a clip can't be made, the quote is still saved |
| Reply in chat | `{quote}`, `{date}`, `{streamer_name}`, `{clip_url}` |
| Update automatically | On by default. See [Updates](#updates) |

The interface follows your OBS language. It's available in Traditional Chinese and English, and other languages get English.

### What to enter for the channel

Open the channel in your browser and paste the whole URL. You can also enter just the username, which is the part after `twitch.tv/`. The display name can be different, so don't use that.

| What you want | Account to connect | This field |
|---|---|---|
| Record your own chat | Yours | Empty |
| Record your own chat, but keep it separate from the account you stream with, so another account (such as a bot) clips and replies | The other account | Your channel |
| Save quotes without connecting to Twitch | None | Your channel |
| Record someone else's chat | Yours | Their channel |

If the channel isn't the account you connected, only quotes are saved at first. A few seconds after you enter the channel, a button called **Allow clips and replies in (channel)** shows up near the top. Press it if you want clips and replies there too. This extra step is there because a scene collection someone gave you could otherwise use your account in another channel. You won't have to do it again unless you change the channel or reconnect your account.

**Keeping it separate from the account you stream with:** the other account creates the clips and sends the replies, so your channel must allow it to clip. If you limit clips to followers or subscribers, it has to follow or subscribe too.

**Recording someone else's chat:**

- Quotes are saved to your computer while they're live and your OBS is open.
- Every quote makes your account reply in their chat, so ask them first. If you don't want to post there, turn off **Reply in chat**.
- If they don't let viewers create clips, the reply has no clip link.
- If their chat blocks links or doesn't let you post, your reply isn't sent, but the quote is still saved.
- **Who can use the command** goes by roles in their channel, so **The streamer** means them, not you.
- You can only record one channel at a time.

### Where to keep the CSV

Documents, the desktop and other drives such as `D:\` all work. Windows doesn't let ordinary programs save to these places, so don't keep the file there:

- directly in `C:\`, outside any folder
- `C:\Program Files` and `C:\Program Files (x86)`, which is also where OBS is installed
- `C:\Windows`

If you try to save a new file there, Windows says you don't have permission, so pick another place. If your file is already there, this window opens when you choose it:

![The window that opens when OBS can't save to the file you chose. Yes copies it to Documents, No lets you choose a folder, and Cancel doesn't copy it](docs/unwritable-en.png)

*The buttons follow your Windows language. In this picture they are Yes, No and Cancel, from left to right.*

Yes and No both make a copy. From then on, new quotes go into the copy, and the original file stays as it is. If the folder already has a file with that name, the copy gets a number, such as `quotes (2).csv`, so nothing is overwritten.

If you press Cancel, the settings page keeps showing "No permission to write here" in orange, and new quotes are kept for later. If you change your mind, choose the file again and you'll get the same question.

### CSV backups

OBS Quotes backs up the CSV before writing to it. Backups go in a `quotes-backup` folder next to the file, with the date and time in the name, such as `quotes 2026-12-23 20.15.30.csv`.

- There's one backup when you choose a file, and another each time the script starts (when you open OBS, switch scene collections or reload the script). If nothing has changed since the last one, no new backup is made.
- The latest 30 are kept, plus the very first one. If you brought in an old file, that's your original from before OBS Quotes touched it.

If the CSV gets damaged or deleted, close OBS, copy the backup you want from `quotes-backup`, give it the original name and put it back in the original folder.

## Updates

OBS Quotes checks GitHub about half a minute after OBS starts, then once a day. A new version is downloaded in the background and **used the next time you open OBS**, so it won't interrupt a stream.

Only files signed by the author are installed. Each download is checked against the public key in the script. The private key isn't on GitHub, so someone who takes over the GitHub account still can't send you other software.

If the CSV needs a repair or a new column, that happens automatically too, after a backup.

If a new version causes trouble, copy `%APPDATA%\obs-studio\plugin_config\quotes-to-csv\previous-version.lua` over `quotes-to-csv.lua` and turn off automatic updates.

## Troubleshooting

Open **Tools → Scripts** and click `quotes-to-csv.lua`. The current status is at the top, and orange lines need your attention. If it looks stuck, press **Refresh this page** at the bottom. If nothing here helps, [report the problem](#report-a-problem).

| What you see | What to do |
|---|---|
| There are no settings on the right | Click `quotes-to-csv.lua` in the list on the left |
| Twitch access has expired | Press **Connect Twitch account** again. Quotes are still saved in the meantime. For the reasons, see [Does the Twitch connection expire?](#does-the-twitch-connection-expire) |
| The channel isn't live, so quotes aren't being saved | Recording starts when you go live. Twitch can take a minute or two to notice. To save quotes at any time, turn on **Save quotes while not live** |
| Couldn't find the channel | Paste its URL, or enter the part after `twitch.tv/`. The display name can be different |
| The channel isn't the account you connected | Press **Allow** if you do want clips and replies there. If you're not sure, clear **Channel URL or username** |
| The file name must end in .csv | Choose a `.csv` file. Quotes are kept until then |
| The file is open in another program | Close Excel. Quotes are kept in the meantime and added to the file afterwards |
| No permission to write here | Choose the file again, and you'll be asked where to copy it. OBS can't save to [these places](#where-to-keep-the-csv) |
| Couldn't back up the CSV this time | Quotes are still saved. The message says why. Once that's fixed, it tries again the next time you open OBS |
| Couldn't create the last clip: the channel isn't live | Clips only work while you're live. The quote has been saved |
| A new clip won't play (error #4000) | Twitch is still processing the video. Try again in a few minutes. It can take around ten |
| Clips are turned off for this channel | Check the clip settings in your Twitch Creator Dashboard |
| Another OBS is already recording | OBS is open twice, or the script was added twice. Only one records, so nothing is duplicated |
| A new version is available but couldn't be installed | Move the script to a folder of your own, such as Documents, and add it again. Or download the new version yourself and replace the old file |
| The command does nothing for some viewers | Make sure their role is checked under **Who can use the command**. If you set a cooldown, they may have sent theirs right after another quote |
| Nothing is recorded | Check that the current scene collection [has the script](#6-add-it-to-your-other-scene-collections). OBS doesn't load scripts in Safe Mode |

## Report a problem

Send an email to dev@etha.network with the diagnostic info and a description of what happened.

1. Open **Tools → Scripts** and click `quotes-to-csv.lua`.
2. Scroll to the bottom of the settings page and press **Copy diagnostic info**.
3. Press Ctrl+V in your email, then answer the three questions at the top:
   - **What happened, and what you expected instead.** For example: "A viewer typed `!quote good night`. It was saved to the CSV, but there was no reply in chat."
   - **Roughly what time it happened**, so it can be matched to the log.
   - **Whether it happens every time or only sometimes.**
4. If you can see the problem on screen, attach a screenshot. Make sure it doesn't show a Twitch authorization code.

It's fine if you've already reloaded the script or restarted OBS. The diagnostic info covers the last few times you opened OBS.

| Included | Not included |
|---|---|
| The versions of the script, OBS and Windows | What the quotes say, or who the viewers are |
| The status and all settings on the settings page, including your Twitch account, the channel, where your CSV is and the names of your scene collections | Your Twitch authorization and password |
| The lines about this script from the OBS log, and when you started and stopped streaming | The rest of the OBS log, such as your hardware and source names |

Your Windows user name is replaced with "…" in file paths. The button only copies the text and never sends it, so you can read it first and delete anything you'd rather not share.

**If OBS won't open, or the settings page doesn't show up:** paste `%APPDATA%\obs-studio\logs` into the address bar of File Explorer and open the newest file in Notepad. Copy the lines that contain `quotes-to-csv` into your email, and answer the three questions above. Don't send the whole file, because it lists your hardware, source names and folder locations.

## Uninstall

1. Press **Disconnect Twitch**.
2. Select `quotes-to-csv.lua` in the list and press the trash button, in every scene collection.
3. Delete the script file and the folder `%APPDATA%\obs-studio\plugin_config\quotes-to-csv`.

Your CSV file and its `quotes-backup` folder are not deleted.

## CSV format

Four columns: `Timestamp`, `Username`, `Quote`, `Clip` (empty when there is no clip), the same as the old plugin. If Excel could run a viewer's message as a formula, a `'` is added in front so that it stays text.

## Privacy

OBS Quotes has no server, and the author can't see or access any data about you or your viewers unless you send it.

| Data | Where it is kept | For how long |
|---|---|---|
| Quotes: time, the viewer's account name, text, clip link. Only messages sent with the command are saved; other chat is read and discarded | The CSV file you choose and the `quotes-backup` folder next to it, or the folder below while that file can't be written | Until you delete it. Only the latest 30 backups and the first one are kept |
| Your Twitch authorization and account name, encrypted | `%APPDATA%\obs-studio\plugin_config\quotes-to-csv` | Until you press **Disconnect Twitch** |

- The clip title (the quote itself) and the chat reply are sent to Twitch, where viewers can see both. You can turn them off.
- Update checks contact GitHub, which sees your IP address, as any web page you open does. Turn off automatic updates to stop this.
- **Copy diagnostic info** only copies to your clipboard. The author sees it only if you send it. See [what's in it](#report-a-problem).
- Nothing is sold, shared or analyzed.
- Viewers who want a quote removed should ask the streamer, who can delete that row from the CSV. Also remove it from the copies in `quotes-backup`, and delete the clip and chat reply.
- Consider telling viewers on your channel page that messages sent with the command are saved.

## Contact

Questions, suggestions, security problems and privacy requests: dev@etha.network. If something isn't working, please [include the diagnostic info](#report-a-problem).

OBS Quotes is an independent project and is not affiliated with Twitch, the OBS Project or Streamlabs.
