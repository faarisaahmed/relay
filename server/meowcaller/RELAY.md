# Where this came from

A copy of https://github.com/purpshell/meowcaller at 59cb69003f2b08f104786cb2d36c94f59e792eaa (MIT, see LICENSE), changed so that it:

- uses go.mau.fi/whatsmeow instead of the author's fork of it;
- includes upstream pull request #74 (calls answered here had no incoming sound, and kept ringing after being answered elsewhere);
- joins the audio relay while an incoming call is still ringing, as in upstream pull request #43 (`onOffer` in engine.go);
- leaves out the examples, the browser debugging extension, the microphone/speaker package and the codec's large test recordings.
