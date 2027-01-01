# PrintGlance

See your Bambu Lab print's progress and finish time in the Mac menu bar. You do not need Bambu Studio, Bambu's cloud, or an account.

<p align="center">
  <a href="https://github.com/talic/PrintGlance/releases/latest"><b>Download PrintGlance</b></a> · Free · macOS 14 or later
</p>

<p align="center">
  <img src="docs/menu-bar.png" alt="PrintGlance in the Mac menu bar, showing 52% and a finish time of 16:25" width="226">
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/print-card-dark.png">
    <img src="docs/print-card-light.png" alt="Print card for a running print on the X2D: finish time 16:25, 1h 24m left, 52%, layer 18 of 29, PLA Matte. Below, three printers: X2D printing, P1S paused, A1 mini idle" width="272">
  </picture>
  &nbsp;&nbsp;
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/paused-card-dark.png">
    <img src="docs/paused-card-light.png" alt="Print card for a paused print: Filament ran out in AMS A, slot 1, and The filament cutter is stuck, each over its error code with a Look up link. Then 52%, layer 18 of 29, 1h 24m left, and the AMS slots" width="272">
  </picture>
</p>

- **Glance at the menu bar.** It shows the percent and finish time. While a print starts, it shows the stage, such as **Heating** or **Leveling**.
- **Know why a print stopped.** When a print pauses or fails, PrintGlance says why in plain words, such as **Filament ran out in AMS A, slot 2.** For less common problems it uses Bambu's own description, when Bambu Studio is on the Mac. It also shows the error code, with a link to Bambu's page about it.
- **Get notified.** When a print is finishing soon, finishes, pauses, or fails, when PrintGlance loses the printer, and when filament runs low. **Quiet Hours** holds the finish notice until morning.
- **Watch up to four printers.** The menu bar shows the one that needs you. The print card lists them all.
- **See your filament.** Each AMS slot shows its color, filament, and how much is left, plus the AMS humidity when the AMS reports it.
- **Private and read-only.** PrintGlance talks to your printers on your Wi-Fi. It never pauses, stops, or starts a print. Your access code stays on your Mac. Other apps on your Mac, such as a print-queue app, can read what your printers are doing from `~/Library/Application Support/PrintGlance/printers.json`; it holds no access code. The only things it fetches from the internet are a check on GitHub for a newer version, once a day or when you ask, and the new version when you click **Update available**. Bambu's descriptions of error codes come from the lists Bambu Studio keeps on your Mac, not from the internet.

PrintGlance works with Bambu Lab printers that show an access code on their LAN or Network page, such as the A1, P1, P2S, X1, H2, and X2D.

Apps that read `printers.json` can use each printer’s optional `reportedAt` time to tell how old its status is. A printer that keeps reporting while idle refreshes that time about every five minutes. After a disconnect the file shows **Offline** until the printer confirms its state again. [How report times work](docs/ARCHITECTURE.md#report-times)

## What you need

- A Mac with macOS 14 or later
- A Bambu printer on the **same Wi-Fi** as the Mac
- The printer's **access code**

## Get the access code from the printer

1. On the printer screen, open **Settings**.
2. Open the **LAN** or **Network** page (the name varies by model).
3. Write down **Access code**.

If PrintGlance does not find the printer, also write down **IP** and **Serial**. If **Serial** is not on that page, look in **Settings** for device info, or on the sticker on the printer.

The Mac and the printer must be on the same Wi-Fi network. Guest Wi-Fi that isolates devices does not work.

## Install PrintGlance

1. Open the [latest PrintGlance release](https://github.com/talic/PrintGlance/releases/latest).
2. Download **PrintGlance.zip** and double-click it to extract it.
3. Drag **PrintGlance** into the **Applications** folder.
4. Open **PrintGlance**. If macOS shows **"PrintGlance" Not Opened**, click **Done**.
5. Open **System Settings > Privacy & Security**. In **Security**, click **Open Anyway**, then click **Open**. Enter your password if macOS asks.
6. The **Add Printer** window opens. Continue with [Connect to your printer](#connect-to-your-printer).

PrintGlance has no Dock icon. It lives in the menu bar as a printer icon. Until you add a printer, **Set Up** shows next to it. If you do not see the icon, turn PrintGlance on in **System Settings > Menu Bar**.

In **… > Settings… > General**, **Detailed** shows progress and finish time. **Progress** keeps the percentage during printing. A triangle in any mode flags another printer that needs attention. Hover over the icon for its name. Open the card and click an AMS heading to see the slots during printing. The affected group opens automatically on a confirmed runout.

When the menu bar is full, macOS hides the icons that don't fit. To keep the PrintGlance icon in view, hold Command and drag it to the right. Icons further right stay visible longest. To make it take less room, open **Settings…**, choose **General** and select **Compact**. The menu bar then shows only the icon, without the percent and finish time. If PrintGlance sees that macOS hid its icon, it tells you once. While the icon is hidden, open PrintGlance from Spotlight or Finder, and the print card opens in a window.

## Connect to your printer

The **Add Printer** window opens the first time you open PrintGlance, and whenever you open the app while no printer is set up. To add another printer, click the printer icon in the menu bar, click **…**, and choose **Add Printer…**.

1. If macOS asks to use the local network, click **Allow**.
2. Under **Printers on this Wi-Fi**, choose your printer. A single new printer is selected automatically. A printer you already added shows **Added**.
3. Enter the **Access code** from the printer's screen. Use the eye to show or hide it. **Name** is optional.
4. Click **Connect**.

PrintGlance waits for the printer to answer. When the window shows **Connected**, the printer is set up. After your first printer, the window says PrintGlance is in your menu bar and offers **Open at login**, which starts turned on. Click **Done**. When macOS asks to send notifications, click **Allow**.

If your printer is not in the list, click **Search Again**. Automatic discovery only lists printers that reply from the same local IPv4 address they report. Networks that forward replies or use public addresses may hide your printer. If it still does not appear, click **Printer not listed?** under the list, then type the IP address and serial number from the printer.

If the printer does not connect, the window says why, such as **The access code was rejected.** Fix the entry and click **Try Again**. To leave without adding the printer, click **Cancel**.

To change a printer's access code or IP address later, click **…** and choose **Edit** followed by the printer's name. Enter the new value and click **Save**. The window shows the serial number but can't change it, because another serial is another printer. Add that one instead. To remove the printer, click **Remove…** in that window. If the printer rejects its access code, the print card shows **Update Access Code…**, which opens the same window.

Changing the selected printer clears its previous code. The access code stays on this Mac. PrintGlance does not send it to the internet.

To see which version you are running, click **…**. The version is near the bottom of the menu.

## Watch a print

Click the printer icon to open the print card.

| Printer | Menu bar | Print card |
|---|---|---|
| Starting | The stage: **Heating**, **Leveling**, **Loading**, **Unloading**, **Calibrating**, **Cleaning**, **Homing**, or **Starting** | The full stage, such as **Loading filament**, plus the finish time and time left when the printer sends them. Right under them, how far the heaters have got, such as **Nozzle 186 / 220° · Bed 48 / 60°**, and the chamber while it heats. Then the filament. The progress bar and layer appear once printing starts. On a dual-nozzle printer, the nozzle shown is the one in use |
| Printing | Percent and finish time | Finish time, time left, percent, layer, filament name, remaining filament, and color. On a dual-nozzle printer such as H2D, **Left** or **Right** next to the filament. If a spool looks set to run out first, an orange mark on the progress bar where it should run out and a line such as **PLA Matte in A2 may run out around 15:45.** |
| Paused | A pause icon and percent | Why it paused comes first. For common problems, a short reason, such as **Filament ran out in AMS A, slot 2.** For other codes, Bambu's own description, read from Bambu Studio's code lists on this Mac; for the few Bambu doesn't describe, **The printer sent a message Bambu doesn't describe.** Under it, the error code, such as **Error 0700-2100-0002-0001**, with **Look up** to open Bambu's page for it in your browser. When the printer sends two codes, each has its own reason. A message the printer was already showing a minute or more before it paused isn't taken as the reason, since it was there before the pause. With no code, **No error reported.** Then the percent, layer, filament, time left (not a finish time, because it moves while paused), and the AMS trays |
| Finished | A checkmark and how long ago it finished, such as **40m ago**. After 2 hours, only the checkmark | How long ago it finished, such as **40m ago**. After 2 hours, the time it finished instead, such as **14:02 yesterday**. Then how long the print took, such as **Took 4h 43m**, when PrintGlance saw it start and finish, and the AMS trays. If PrintGlance was not running when the print finished, no time |
| Failed | An X | **Failed**, the reason as for Paused, and the error code with **Look up**. Then how far it got, such as **Stopped at 52% · Layer 18 / 29**, and the AMS trays. The **Print Failed** notice starts with the reason and ends with the error code |
| Canceled | A stop icon | **Canceled**, in gray. Then how far it got, such as **Stopped at 52% · Layer 18 / 29**, and the AMS trays. The printer reports a canceled print as failed, but PrintGlance tells them apart and sends no **Print Failed** notice |
| Idle | A printer icon | The printer name and each slot, named like the printer screen (**A1**…**D4**, **HT-A**, **External**): color, filament, and remaining percent, or **Empty**. An external spool shows no percent, because the printer can't measure it. An empty external holder isn't listed. Slots sit under a header such as **AMS A · Dry** or **AMS B · Humidity 23%** when there is more than one AMS or the AMS reports humidity. An orange symbol appears when the AMS is humid: **Humid**, or 60% and up |
| Offline | A Wi-Fi icon with a slash if the printer was printing or paused, rejected its access code, or answers but sends no status when asked again. Otherwise a moon: the printer is probably switched off | When PrintGlance last heard from the printer, such as **Last update 14:02**, and what it was doing: **Was printing · 52% · Layer 18 / 29** with **Expected to finish 16:25**, or **Was paused at 52%**. Then why PrintGlance cannot reach the printer, when it knows. With the moon, the card says **It may be switched off.** A printer that answers but sends no status when asked again says **Connected, but the printer hasn't sent its status.** PrintGlance keeps asking, less and less often |

While PrintGlance connects, **…** shows next to the printer icon.

Times follow your Mac's 12- or 24-hour setting. If the job finishes after today, the finish time includes the day, such as **4:25 PM tomorrow**.

A printer's own time left ends with the last layer. It then takes a few more minutes, to unload the filament for one, before it reports the print finished. PrintGlance learns how many from the prints it watches finish, and adds them to the finish time, the time left, and **Print Finishing Soon**. It uses the middle of that printer's last five prints. Until it has watched one finish, it shows the printer's own number. If the printer finishes while disconnected, PrintGlance leaves that print out of the calculation.

## Watch more than one printer

PrintGlance watches up to four printers. To add one, click **…** and choose **Add Printer…**.

The menu bar shows the printer that needs you most:

1. A paused printer
2. A printing or starting printer. If several are printing, the one you last clicked, otherwise the one finishing soonest
3. A printer that lost its connection during a print
4. A failed printer
5. A finished or canceled printer
6. The printer you last clicked, otherwise the first one
7. A printer that is probably switched off: it wasn't printing when PrintGlance last heard from it, or it hasn't answered since PrintGlance started

The print card opens on the same printer. When the card's title is the job, the line under it names the printer, such as **X2D · Printing**. Below the card, each printer has a row, in the order you added them. A printing row shows the percent and finish time, such as **52% · 4:25 PM**. Other rows show the state, such as **Paused** or **Idle**. A paused printer's icon is orange, and a failed printer's icon is red.

Click a row or press Command and its number (1 to 4) to see that printer on the card. The next time you open the card, it shows the menu bar's printer again.

To change or remove a printer, Control-click its row and choose **Edit…** or **Remove…**. PrintGlance asks before it removes a printer.

## See recent prints

To see recent prints, click **…** and choose **History**. PrintGlance keeps the last 50 jobs on this Mac, newest first. Each row shows the job name, when it started (such as **14:02** under **Yesterday**), how long it took when PrintGlance saw it start and finish, and **Finished**, **Failed**, **Canceled**, or **Printing**. **Failed** is red, with the reason below it when the printer gave one, such as **The nozzle may be clogged.** A print that paused says how often and why, such as **Paused: The build plate is missing or out of place.** With more than one printer, each row also names the printer, unless the printer's name is already the row's title.

Press Command-Y with the card open to see History. Filter by printer or outcome. Expand a job for the full name, recorded times, filament and each pause. If PrintGlance joined midway, **First seen** replaces the start time. The window button opens a resizable copy. Filters only affect the view. To save the list, click **Export CSV**. To clear it, click **Clear History…** below the list, then click **Clear**. A print in progress stays. To return to the print card, click the back arrow next to **History**, or press Esc.

## Turn on notifications

Choose **… > Settings… > Notifications**. Turn on the events you want:

- **Print Paused**
- **Print Failed**
- **Print Finished**
- **Print Finishing Soon**, shown with how early, such as **10 Minutes Before**
- **Lost Connection**
- **Low Filament**
- **Quiet Hours**, shown with its hours, such as **10 PM–7 AM** or **Off**

**Quiet Hours** starts turned off. The others start turned on.

Each notice names the printer first, then the job and how far it got, then why. A paused print reads **X2D paused**, then **Benchy · 52%**, then a short reason for common problems, such as **Filament ran out in AMS A, slot 2.** For other codes it gives Bambu's own description. When neither PrintGlance nor Bambu Studio's lists know the code, the notice gives the code instead. With no code, a paused print reads **The printer reported no problem. It was probably paused on the printer or in an app.** A slot that reports a runout shows **Runout** instead of its remaining estimate. The print card always lists the codes, each with **Look up**. Notification Center stacks each printer's notices on their own.

A notice leaves Notification Center once it's no longer true. When a printer starts or resumes printing, its finished, paused, and failed notices go. When PrintGlance hears from a printer again, its lost connection notice goes. **History** keeps what happened to each print.

**Print Finishing Soon** tells you shortly before the print ends, so you can be at the printer. To choose how early, open it and choose **5 Minutes Before**, **10 Minutes Before**, **15 Minutes Before**, or **30 Minutes Before**. To stop it, choose **Off**. It starts at 10 minutes. PrintGlance waits for progress and a positive time estimate. If a print starts inside your warning window, the reminder waits until halfway through the print. If PrintGlance first sees a print already under way inside that window, it tells you straight away how much time is left. The printer's time left can run fast or slow, such as after you change the print speed. If it reaches your choice early, the notice comes then. Pause or a lost connection cancels that notice until printing resumes. If the print ends first, or you choose **Off**, that notice is canceled. Once the notice has come, a pause or a slow printer doesn't send it again. It comes again only if the time left climbs to more than 10 minutes above your choice.

**Lost Connection** tells you when PrintGlance stops hearing from a printer during a print, such as **Lost connection to X2D** with **Benchy was at 52%. PrintGlance keeps trying.** It is not sent while this Mac has no network, or for 2 minutes after this Mac's network changes, because then the Mac lost the connection, not the printer.

**Low Filament** tells you once per print and slot when the spool in use drops below 20% while a print is starting or running, such as **X2D low on filament** with **PLA Matte in A2 is at 15%.** It also tells you once per print when a spool looks set to run out before the print ends, and about when, such as **X2D may run out of filament**.

PrintGlance estimates the runout from the trend in the spool's remaining percent as the print progresses. It needs a Bambu spool with an RFID tag and **Update Remaining Capacity** turned on for the AMS. That percent is a rough gauge: it can swing by ten points while a spool feeds. So PrintGlance waits until the spool has fallen by twice those swings, no faster than a nozzle can melt filament, and has used about a third of what it had when the print started. The notice comes later that way, and is rarely wrong. If a spool runs out without one, the printer pauses and you get **Print Paused**. The time is worked out from how fast the print has really moved so far. It ignores readings below 5%, where the AMS estimate swings by a couple of points and can read 0% with filament left, so a spool that starts the print nearly empty gets only the 20% warning. If another AMS slot holds the same filament and color, the line adds that the AMS may switch to it, which depends on the AMS backup setting on your printer.

**Quiet Hours** keeps the night quiet. To choose the hours, open it and choose **9 PM–6 AM**, **10 PM–7 AM**, **11 PM–8 AM**, or **Midnight–9 AM** on this Mac's clock. On a 24-hour clock they read **22:00–07:00**. To stop it, choose **Off**. In those hours, **Print Finished** waits until the hours end. If the next print starts before then, or you turn **Print Finished** off, the held notice is dropped. **Print Finishing Soon** is skipped in those hours. **Print Failed**, **Print Paused**, **Lost Connection**, and **Low Filament** still appear.

To see the printer a notice is about, click the notice. The print card opens in a window on that printer. A paused or failed notice with an error code also has **Look Up**. It opens Bambu's page for that code in your browser, like **Look up** on the print card.

When macOS asks for notification permission, click **Allow**. PrintGlance asks when you finish adding your first printer, or the first time a print starts. If notifications for PrintGlance are turned off in System Settings, the **Notifications** tab starts with **Notifications Are Off…**. Choose it to open System Settings at PrintGlance.

Notices stay on this Mac. They do not appear on iPhone.

## Start PrintGlance when you log in

To start PrintGlance when you log in, choose **… > Settings… > General** and turn on **Open at Login**. PrintGlance also offers this after you add your first printer. If macOS needs your approval, allow PrintGlance in **System Settings > General > Login Items**.

To quit, click **…** and choose **Quit PrintGlance**.

## Update PrintGlance

Once a day PrintGlance checks GitHub. When a newer version is on GitHub, the print card shows **Update available**.

To check now, click **…** and choose **Check for Updates…**. The card shows **Update available**, or **PrintGlance is up to date**.

Click **Update available**. PrintGlance downloads the new version and checks that its developer signed it. Then it replaces itself and opens again. Your printers, settings, and history stay. If the card says **Can't install the update**, try again later.

Versions before 1.6 can't install updates. Neither can a copy opened straight from **Downloads**, or one your Mac account can't change, such as one an administrator put in **Applications**. Update those by hand:

1. Click **Update available**, or click **…** and choose **Download PrintGlance** followed by the new version number. Your browser downloads **PrintGlance.zip**. If it opens the release page instead, download **PrintGlance.zip** there.
2. Double-click **PrintGlance.zip** to extract it.
3. Drag **PrintGlance** into the **Applications** folder. Replace the existing app when macOS asks.
4. Open **PrintGlance**. If macOS shows **"PrintGlance" Not Opened**, click **Done**.
5. Open **System Settings > Privacy & Security**. In **Security**, click **Open Anyway**, then click **Open**.

Your printer IP, serial, and access code stay on this Mac.

## If it cannot connect

- Mac and printer are on the same Wi-Fi
- The printer is switched on and has finished starting up
- Access code matches the printer's LAN or Network page. If the print card shows **Update Access Code…**, click it to enter the code again
- PrintGlance is turned on for the local network in **System Settings > Privacy & Security > Local Network**
- If you entered the IP address, it matches the printer's LAN or Network page
- If PrintGlance says the printer at this IP address has another serial, check the serial number you entered, or whether another printer now has that IP address

You do not need **LAN Only Mode** or **Developer Mode**. PrintGlance only reads status, which Bambu allows while the printer is connected to Bambu's cloud. LAN Only Mode turns off Bambu Handy and printing from outside your network.

## iPhone widget (build it yourself)

The `iOS` folder has a small iPhone app with a Home Screen and Lock Screen widget. It watches up to four printers, like the Mac app, and shows their progress, finish times, and why a print paused. The widget shows the printer that needs you, the same one the menu bar picks. The medium size shows two printers side by side. There is no download. You build it with Xcode onto your own iPhone.

The iPhone talks to the printer on your Wi-Fi, the same way the Mac does. It does not need the Mac. The iPhone shows the printer's own time left, without the minutes the Mac app learns to add. The app checks the printers when you open it. The widget requests a refresh every 15 minutes during a print, including pauses, and once an hour otherwise. It can ask sooner near the estimated finish. iOS decides when to refresh.

1. Create `iOS/Local.xcconfig` with your Apple team ID and a bundle ID that nobody else has registered:

   ```
   DEVELOPMENT_TEAM = ABCDE12345
   PG_ID = com.yourname.PrintGlance
   ```

2. Open `iOS/PrintGlance.xcodeproj`, choose your iPhone, and click **Run**.
3. Open the app. The **Add Printer** screen opens. When iOS asks to find devices on your local network, tap **Allow**.
4. Under **Printers on this Wi-Fi**, tap your printer. A printer you haven't added shows its serial number, which the printer's screen also shows. One you already added shows **Added**. If your printer is not listed, tap **Search Again**, or type its IP address and serial number.
5. Enter the **Access code** from the printer's screen. Use the eye to show or hide it. **Name** is optional. Tap **Connect**.
6. Touch and hold the Home Screen or Lock Screen, tap **Edit**, then **Add Widget**, and choose **PrintGlance**.

The app adds the printer when it answers, and shows its card. If it does not answer, the app says why, such as **The access code was rejected.** Fix the entry and tap **Connect** again, or tap **Cancel**.

The app lists printers in the order you added them. Tap a printer for its last reading, error codes and filament slots. Pull down to refresh. **Last seen** marks older data or a failed refresh. **Finish unconfirmed** means the estimate has passed without a new reading.

To add another printer, tap **+**. To change a printer, tap its card, tap **Edit**, make your changes and tap **Save**. To remove it, tap **Remove Printer** in Edit or swipe left on its card, then confirm.

The access code you enter stays on that iPhone. Like the Mac app, the iPhone app only reads status and never pauses, stops, or starts a print. With a free Apple account, an app you build yourself stops opening after 7 days. Run it from Xcode again to renew it.

## License

MIT. See the `LICENSE` file.

PrintGlance is not made by or affiliated with Bambu Lab.
