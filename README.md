# Place Facts

Talk with Claude through Ray-Ban Meta glasses. Made for visiting places: look at a fort, a statue or an old building, double-tap your glasses, and hear its history.

- **Double-tap and talk:** Claude answers, then listens for your reply. It takes a photo when it needs to see.
- **Double-tap and say nothing:** it takes a photo and tells you what you are looking at.
- **Ask "what am I looking at?":** it asks for context first, such as where you are, then takes the photo and answers.
- **Talk over it, or double-tap:** it stops and listens. A single tap just stops it.
- **Memory:** it remembers earlier conversations, also after you stop.

Press Start once with the app on screen. After that the phone can stay in your pocket. A session ends by itself after 30 minutes without use.

## What you need

- Ray-Ban Meta glasses, with Developer Mode switched on in the Meta AI app
- An iPhone on iOS 17.2 or later
- Your own Claude API key, typed into the app. An answer costs about 1 to 2 cents.
- Optional: a free [Deepgram](https://deepgram.com) key for a natural voice. Without one, the iPhone's own voice is used.

Hearing taps uses a part of Meta's toolkit that is still marked experimental. The Talk button and the iPhone's Action Button do the same thing.

## Privacy

- Your API key stays in the iPhone's Keychain. There is no key in this repository.
- Photos are never saved. Each one is held in memory and sent to the Claude API.
- Sound is never saved. The microphone stays on during a session, but sound is only used while the app is listening. Speech becomes text on the phone when the phone supports that, and otherwise through Apple.
- The text of your conversations is saved on your phone and sent to Claude as memory. Setup has a button to forget it.
- With a Deepgram key, the answers are sent to Deepgram to be read out. Your questions and photos are not.
- Location is off until you switch it on.

## Build

GitHub Actions builds an unsigned IPA on every push to `main`. Download it from the run's artifacts and sign it with your own Apple ID.

Claude can be wrong about a place. Check anything important.
