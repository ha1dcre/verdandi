# Verdandi with Max for Live

Both devices and the parambridge mod were created by **@infelizmentesim**. Thanks for sharing them and for tracking down the mod discovery problem on macOS.

Download **Verdandi-Max-for-Live.zip** from the [Verdandi 0.1.14 release](https://github.com/ha1dcre/verdandi/releases/tag/v0.1.14) and unzip it. Use Verdandi 0.1.14 or newer and Ableton Live 12 with Max for Live on the same Mac. The devices send controls over OSC. You can use them with standalone Verdandi or alongside the AUv3.

Copy the **Live Devices** folder into your Ableton User Library. From Live’s browser, drag the device you want onto a MIDI track. You can use either one independently or both together.

## Verdandi to Max v0.4.1

Map Live dials to the running script’s parameters. Keep `parambridge_ui_041.js` beside `Verdandi to Max v0.4.1.amxd`.

1. Launch Verdandi once to create its folders, then quit it. In Finder press Shift-Command-G, enter `~/norns/dust/code` and copy the entire **parambridge** folder there. The file should be at `~/norns/dust/code/parambridge/lib/mod.lua`. No edits to Verdandi’s Lua files are needed.
2. Open Verdandi and go to **SYSTEM → MODS**. Select **PARAMBRIDGE** with E2 and turn E3 clockwise. A plus sign means it will load at startup. Quit and reopen Verdandi. A dot beside PARAMBRIDGE confirms it loaded.
3. Load a script. In Live, click **list** if the menus are empty. Pick a parameter above a dial. Turn the dial to control it, or change it in Verdandi to see Live follow.
4. Use **add** and **remove** for one to eight columns. Click the square beside **freeze** to lock the layout to the current script. The dials stop sending if you load another script. Click the square again to unlock.
5. Save your Live Set. It remembers the column count, each script’s assignments and the Freeze setting. To save the parameter values themselves, use a PSET in Verdandi.

**Upgrading from v0.4** — Replace the old device in a copy of your Set, reselect any missing assignments and check your automation and MIDI mappings. Older Sets that saved only dial values cannot recover the missing parameter names.

Use one instance of Verdandi to Max at a time. It listens for replies on UDP port 10112. Only visible script controls appear in the menus. System, text and file parameters are omitted.

## Verdandi Hardware Control v3.3

Control Verdandi’s E1–E3 encoders and K1–K3 keys directly. This device works without parambridge.

1. Load a script and drag the number boxes beside E1–E3 to test the encoders. Toggle K1–K3 on to hold a key and off to release it.
2. For hardware control, use endless encoders set to relative mode. In Live press Command-M, map the encoders to E1–E3 and map buttons or pads to K1–K3.
3. Choose the matching relative mode for each encoder mapping. For a MIDI Fighter Twister set to ENC 3FH/41H use **Relative (Bin Offset)**. Press Command-M again and save the Set.

The dials recenter at 64. **Speed** adjusts steps per click and **Accel** sets how much of the controller’s acceleration to keep. The device ignores input for about a second at startup while Live restores settings.

Both devices send to Verdandi on UDP port 10111. If controls do nothing, check that Verdandi is running. For missing parameter menus, check the dot beside PARAMBRIDGE, reload the script and click **list**.
