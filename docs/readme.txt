Welcome to FastRoute for Mac! FastRoute is designed to be an Audio Hijack type of application, built specifically for accessibility, so it is completely usable with VoiceOver and from the keyboard. It is the Mac version of FastRoute for Windows, and the two can share sessions: a session exported on one opens on the other.

When you first launch FastRoute, you will land in the sessions list. FastRoute categorizes all of your different routing situations as sessions. For instance, you could have a session to record from your web browser, a session to route your microphone to a virtual audio device such as BlackHole, sessions to route individual apps or your system audio to a virtual device with effects, and so on, and run them all independently of each other.

The sessions list is empty to begin with, so press Command-N to create a session. You'll be asked for the session's title. Press Return, and you're in the session window.

The session window contains the blocks library, an outline of input blocks, effect blocks and output blocks.

Input blocks are things like input devices, application capture, system audio capture and internet radio streams.

The first time a session captures an application or the system audio, macOS asks whether FastRoute may record system audio, and the first time it uses a microphone it asks about that. Both answers can be changed later in System Settings, under Privacy & Security.

An application block can also be pointed at whatever application is in front instead of at one you name, either deciding once when the block starts or following the front application as it changes. The best way to use that is to hide FastRoute to the menu bar and start the session from a global hotkey, so FastRoute itself is never the application in front.

Effect blocks are blocks you can use to enhance your audio. This may be an EQ, a normaliser, a pitch shifter, a denoiser, a compressor or limiter, or a stereo channel mixer.

As well as the ten band EQ there's a four band parametric one, where each band has its own shape, frequency, gain and Q, so you can go after one specific frequency instead of a whole octave. There is also a noise gate for the hiss between the words, and you can use your own plugins: every Audio Unit effect on your Mac is listed automatically, with nothing to scan, and for CLAP and VST3 you add the folders they live in under Settings and press Scan. They turn up in the blocks library under External Effects. Their parameters are all listed as text so you can read and set them with the keyboard, and there's a button to open the plugin's own window if you want it.

There's also a pitch shifter, which moves the pitch up or down without changing the speed. Set it in whole semitones and in cents for anything in between. It has to work a window of sound at a time, so it delays the audio by that window, and the quality setting is really a choice of how much delay you want to spend: best is 120 ms, balanced is 60 and low delay is 30. Set to no shift at all it costs nothing and delays nothing. It doesn't keep formants, so a voice shifted up goes up whole, chipmunk and all.

Output blocks are where you want to send your audio. This may be a recording file, an output device, a device on another computer over the network, an internet live stream or similar.

You can also send audio to another computer and receive it there, with the Net Send and Net Receive blocks - including between a Mac and a Windows PC running FastRoute. On the same network you don't need to know any addresses: a sender announces itself, so the receive block just lists what it can hear and you pick one. For a machine further away, start the Net Send block first and then type that machine's name or address into a Net Receive block on the other one - the receiving end asks for the audio, so you don't have to open anything up on that side. It also speaks VBAN, so it works with VoiceMeeter and with the VBAN apps on phones and tablets. You can send plain PCM, FLAC if you want it lossless but smaller, or Opus if you're going over Wi-Fi and want it small. The buffer setting is how much unevenness the network is allowed before you can hear it; 60 ms is fine on a cable, Wi-Fi usually wants more.

These blocks can be placed in whatever order you want. For instance, if you want the audio to be sent through an EQ to your audio device, but not when recording, you could place your input blocks, then your Recorder block to capture the raw signal, then your EQ blocks and then your output device block, so only the output device gets the equalised audio.

Use Command-Up Arrow and Command-Down Arrow to move blocks. If a session is running, you hear the change immediately.

Press Return on a block in the blocks list to open its parameters window. Press Space to switch that block on or off.

A parameters window has no OK or Apply button: every change takes effect as you make it, so in a running session you hear it straight away, and it is saved as you go. Command-Z undoes a change, and Escape or Command-W closes the window. You can leave it open beside the session window and keep adjusting while you listen. Up Arrow and Page Up raise a slider and Down Arrow and Page Down lower it, and each slider reads out what it's actually set to, like 250 Hz or hard left or -6 dB, rather than a percentage of how far along it is.

Press Shift-F10, or VoiceOver's VO-Shift-M, on a block to get its other options, such as setting a global hotkey to switch that block on or off.

To run a session, press Command-R.

Option-Up Arrow and Option-Down Arrow raise and lower the volume of the block you're on.

Press F2 on a block to give it a name of your own, which is handy when you have two of the same kind in one session.

Both the session window and the sessions list have a read-only field at the bottom telling you what's running and for how long, and if you're recording, how long for and how big the file is so far.

FastRoute keeps its settings in your Library folder, under Application Support/FastRoute. If you'd rather carry them about with the program, put a sessions.json file in the same folder as FastRoute.app, and FastRoute will keep everything there instead - so the whole folder can go on a memory stick.

Outside the session window, in the sessions list, Shift-F10 or VO-Shift-M on a session lets you change things like whether it runs when FastRoute starts. "Run at Startup" starts it every time; "Resume at Startup If It Was Running" starts it only if it was running when you last quit FastRoute, so quitting with a session going brings it back next time, and stopping it first doesn't. Command-R in the sessions list runs the selected session.

Press Command-comma to open Settings. As in any Mac app, settings take effect as soon as you change them; there's nothing to confirm.

You can hide FastRoute to the menu bar with Command-H. The default global hotkey to bring it back, and hide it again, is Shift-Option-Command-R. It isn't Control-Option-R as on Windows, because Control and Option together are VoiceOver's own keys.
