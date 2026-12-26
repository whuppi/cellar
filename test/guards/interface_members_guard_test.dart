// vm-only: reads the sources of lib with dart:io, and parses them.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import 'api_surface.dart';
import 'interface_members.dart';

/// An application implements these interfaces, so no 2.x release adds to one:
/// each says so, and its members are held to test/guards/interface_members.txt.

const _frozenSentence =
    'No 2.x release adds a member or a parameter here. A new ability is a new '
    'capability, or a second interface that extends this one.';

void main() {
  test('every public interface says that no 2.x release adds to it', () {
    final silent = [
      for (final declaration in publicInterfaces)
        if (!docTextOf(declaration).contains(_frozenSentence))
          declaration.namePart.typeName.lexeme,
    ];
    expect(silent, isEmpty, reason: 'the doc of each needs: $_frozenSentence');
    expect(publicInterfaces, isNotEmpty);
  });

  test('the members of every public interface are the listed ones', () {
    expect(
      renderInterfaceMembers().split('\n'),
      File(interfaceMembersFile).readAsLinesSync().followedBy(['']),
      reason:
          'an application implements these interfaces, so a change of a member '
          'or a parameter is a major version. A new ability is a new '
          'capability, or a second interface that extends the first '
          '(docs/UPDATING.md, S3c). Where the change is meant, '
          '`make interface-members` writes the list.',
    );
  });
}
