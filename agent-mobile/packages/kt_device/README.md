# kt_device

Native side of the phone agent (`agent-mobile`), channel `kidstalk/device`:

- **Android:**
  - device admin "force lock" (`lockNow`)
  - usage stats: the app in front and today's screen time
  - screen on/locked, battery, media volume
  - transient audio focus (pauses YouTube or music while a message is read)
- **iOS:** Apple push registration (the token for the relay) and the battery. iOS gives apps nothing else here.

It is a plugin (not code in the app) so that Android registers it in the background service's Flutter engine too.
