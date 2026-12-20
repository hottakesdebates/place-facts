# Place Facts

Look at a fort, a statue or an old building through Ray-Ban Meta glasses, press one button, and hear its history.

1. The glasses take a photo.
2. The photo goes to Claude, with the place name or location if you give one.
3. The answer is read out loud, through the glasses when they are your phone's audio output.

You can then ask follow-up questions about the same photo.

## What you need

- Ray-Ban Meta glasses, with Developer Mode switched on in the Meta AI app
- An iPhone on iOS 17.2 or later
- Your own Claude API key, typed into the app. An answer costs about 1 cent.

## Privacy

- Your API key stays in the iPhone's Keychain. There is no key in this repository.
- The app saves no photos. Each one is held in memory and sent to the Claude API.
- Location is off until you switch it on.

## Build

GitHub Actions builds an unsigned IPA on every push to `main`. Download it from the run's artifacts and sign it with your own Apple ID.

Claude can be wrong about a place. Check anything important.
