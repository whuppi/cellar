# cellar example_flutter

A Flutter app that runs cellar's example tour on a phone or a simulator. It
is a shell, not a second demo. The tour is `example/main.dart`, and
`lib/tour.dart` is a byte copy of that file, written by `make example-tour`.
`test/guards/example_tour_guard_test.dart` fails when the two differ, and its
message names that target. The app adds a progress state, an error state that
shows the error, and a button that runs the tour again.

The full Flutter demo, with screens over cellar's storage, is in
`cellar_flutter/example`.

## Run

From the package root, with an iOS simulator or an Android emulator booted:

```bash
# the app on the booted device
cd example_flutter && fvm flutter run

# cellar's phone suite and the tour's phone test, on the booted device
make test-device
```

`make test-device` finds the device itself; pass `DEVICE=<id>` to choose one.

## Phone tests

- `integration_test/suite_test.dart` runs cellar's own batteries on the
  device.
- `integration_test/tour_test.dart` checks that the tour runs to its end
  without an error and that a line of each section is on screen.

`make test-device` runs both, one after the other. Where `cellar_ciphers` cannot
be had it runs the suite alone, and says that the tour did not run.
