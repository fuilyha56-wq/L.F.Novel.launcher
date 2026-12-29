import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/agent/permissions/permissions.dart';

void main() {
  test(
    'new image tools have complete source-specific permission descriptors',
    () {
      const expected =
          <String, (AgentPermissionDomain, AgentPermissionOperation)>{
            'read_image_metadata': (
              AgentPermissionDomain.file,
              AgentPermissionOperation.read,
            ),
            'read_precise_reference_image': (
              AgentPermissionDomain.preciseRefLibrary,
              AgentPermissionOperation.read,
            ),
            'read_vibe_library_image': (
              AgentPermissionDomain.vibeLibrary,
              AgentPermissionOperation.read,
            ),
            'replace_precise_reference_image': (
              AgentPermissionDomain.preciseRefLibrary,
              AgentPermissionOperation.overwrite,
            ),
            'replace_vibe_library_image': (
              AgentPermissionDomain.vibeLibrary,
              AgentPermissionOperation.overwrite,
            ),
          };
      for (final entry in expected.entries) {
        final descriptor = describeAgentToolPermission(entry.key);
        expect(descriptor.toolName, entry.key);
        expect((descriptor.domain, descriptor.operation), entry.value);
        expect(descriptor.mayConsumeAnlas, isFalse);
      }
    },
  );

  test(
    'library replacement asks in ordinary mode and is blocked read-only',
    () {
      final ordinary = agentPermissionPolicy(
        safeMode: false,
        fullAccess: false,
      );
      final safe = agentPermissionPolicy(safeMode: true, fullAccess: false);
      final descriptor = describeAgentToolPermission(
        'replace_vibe_library_image',
      );
      expect(
        ordinary.decide(descriptor.domain, descriptor.operation),
        AgentPermissionDecision.ask,
      );
      expect(
        safe.decide(descriptor.domain, descriptor.operation),
        AgentPermissionDecision.block,
      );
      expect(
        describeAgentToolPermission('read_image_metadata').operation,
        AgentPermissionOperation.read,
      );
    },
  );

  test(
    'dynamic source permission denies unknown references and follows domains',
    () {
      final descriptor = describeAgentToolPermission('read_image_metadata');
      final policy = agentPermissionPolicy(safeMode: false, fullAccess: false);
      expect(
        descriptor.allowsImageSource(policy, const {
          'resource_ref': {'kind': 'unknown'},
        }),
        isFalse,
      );
      expect(
        descriptor.allowsImageSource(policy, const {
          'resource_ref': {'kind': 'vibeLibraryEntry'},
        }),
        isTrue,
      );
      final scoped = AgentPermissionPolicy({
        AgentPermissionDomain.file: AgentAccessMode.readOnly,
        AgentPermissionDomain.preciseRefLibrary: AgentAccessMode.allowWrite,
      });
      expect(
        descriptor.allowsImageSource(scoped, const {'path': 'a.png'}),
        isTrue,
      );
      const ref = {
        'resource_ref': {'kind': 'vibeLibraryEntry'},
      };
      expect(descriptor.allowsImageSource(scoped, ref), isFalse);
      final replace = describeAgentToolPermission(
        'replace_precise_reference_image',
      );
      expect(replace.allowsImageSource(scoped, ref), isFalse);
      expect(
        replace.allowsImageSource(
          AgentPermissionPolicy({
            AgentPermissionDomain.preciseRefLibrary: AgentAccessMode.allowWrite,
          }),
          const {'image_path': 'a.png'},
        ),
        isFalse,
      );
      final tiled = describeAgentToolPermission('tiled_upscale');
      expect(
        tiled.allowsImageSource(
          AgentPermissionPolicy({
            AgentPermissionDomain.generation: AgentAccessMode.allowWrite,
          }),
          const {'image_path': 'a.png'},
        ),
        isFalse,
      );
      expect(
        tiled.allowsImageSource(
          AgentPermissionPolicy({
            AgentPermissionDomain.generation: AgentAccessMode.allowWrite,
            AgentPermissionDomain.localGallery: AgentAccessMode.blocked,
          }),
          const {
            'resource_ref': {'kind': 'localGalleryImage'},
          },
        ),
        isFalse,
      );
      expect(
        tiled.allowsImageSource(
          AgentPermissionPolicy({
            AgentPermissionDomain.generation: AgentAccessMode.allowWrite,
            AgentPermissionDomain.localGallery: AgentAccessMode.readOnly,
          }),
          const {
            'resource_ref': {'kind': 'localGalleryImage'},
          },
        ),
        isTrue,
      );
    },
  );
}
