import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/utils/hard_edge_mask_exporter.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/core/history_manager.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/export/image_exporter_new.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/layers/layer.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/layers/layer_manager.dart';

import '../../helpers/shared_compute_gate.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('exports additional mask rects as white hard-edge pixels', () async {
    final bytes = await HardEdgeMaskExporter.exportAsync(
      const HardEdgeMaskExportInput(
        width: 8,
        height: 6,
        strokes: [],
        baseMasks: [],
        additionalRects: [Rect.fromLTWH(0, 0, 3, 2)],
      ),
    );

    final mask = img.decodeImage(bytes)!;
    expect(mask.width, equals(8));
    expect(mask.height, equals(6));
    expect(mask.getPixel(0, 0).r, equals(255));
    expect(mask.getPixel(2, 1).r, equals(255));
    expect(mask.getPixel(3, 1).r, equals(0));
  });

  test('background exports wait for the shared compute gate', () async {
    const input = HardEdgeMaskExportInput(
      width: 8,
      height: 6,
      strokes: [],
      baseMasks: [],
      additionalRects: [Rect.fromLTWH(1, 1, 4, 3)],
    );

    final bytes = await expectQueuedBehindSharedComputeGate(
      () => HardEdgeMaskExporter.exportAsync(input),
    );
    final raster = await expectQueuedBehindSharedComputeGate(
      () => HardEdgeMaskExporter.exportRasterAsync(input),
    );

    final expectedRaster = HardEdgeMaskExporter.exportRaster(input);
    expect(bytes, orderedEquals(HardEdgeMaskExporter.export(input)));
    expect((raster.width, raster.height), (8, 6));
    expect(raster.mask, orderedEquals(expectedRaster.mask));
  });

  test('draws stroke polylines and erases over earlier strokes', () async {
    final bytes = await HardEdgeMaskExporter.exportAsync(
      const HardEdgeMaskExportInput(
        width: 16,
        height: 8,
        strokes: [
          HardEdgeMaskStroke(
            points: [Offset(1, 4), Offset(14, 4)],
            size: 5,
            isEraser: false,
          ),
          HardEdgeMaskStroke(
            points: [Offset(8, 4)],
            size: 5,
            isEraser: true,
          ),
        ],
        baseMasks: [],
        additionalRects: [],
      ),
    );

    final mask = img.decodeImage(bytes)!;
    expect(mask.getPixel(2, 4).r, equals(255));
    expect(mask.getPixel(8, 4).r, equals(0));
    expect(mask.getPixel(13, 4).r, equals(255));
  });

  for (final shape in BrushShape.values) {
    test('$shape paints and erases the same corners on CPU and Canvas', () async {
      const region = Rect.fromLTWH(-16.25, 7.5, 64, 48);
      final layer = Layer();
      addTearDown(layer.dispose);
      void stroke(List<Offset> points, double size, {bool erase = false}) {
        layer.addStroke(
          StrokeData(
            points: [for (final p in points) p + region.topLeft],
            size: size,
            shape: shape,
            color: const Color(0xFF123456),
            opacity: 0.4,
            hardness: 0.2,
            isEraser: erase,
          ),
        );
      }

      stroke(const [Offset(10, 10)], 10);
      stroke(const [Offset(38, 10), Offset(38, 10)], 20);
      stroke(const [Offset(38, 10)], 10, erase: true);
      stroke(const [Offset(1, 40), Offset(28, 19), Offset(60, 42)], 5);
      stroke(const [Offset(56, 42), Offset(30, 24)], 3, erase: true);
      final dtos = layer.toHardEdgeMaskStrokes(origin: region.topLeft);
      expect(dtos.map((s) => s.shape), everyElement(shape));
      expect(dtos.first.points.single, const Offset(10, 10));
      final cpu = await ImageExporterNew.exportLayerMaskRaster(layer, region);
      final gpu = img.decodePng(await ImageExporterNew.exportMaskFromLayers(
        [layer],
        region,
        forceHardEdges: true,
      ))!;
      expect(
        [for (final p in gpu) p.r.toInt() == 255 ? 1 : 0],
        orderedEquals(cpu.mask),
      );
      final square = shape == BrushShape.square;
      for (final x in [5, 14]) {
        for (final y in [5, 14]) {
          expect(_redAt(gpu, x, y), square ? 255 : 0);
          expect(_redAt(gpu, x + 28, y), square ? 0 : 255);
        }
      }
      expect(_redAt(gpu, 10, 10), 255);
      expect(_redAt(gpu, 38, 10), 0);
      expect(_redAt(gpu, 15, 10), 0);
    });

    test('$shape keeps odd widths on unevenly sampled horizontal strokes', () {
      final raster = HardEdgeMaskExporter.exportRaster(
        HardEdgeMaskExportInput(
          width: 96,
          height: 16,
          strokes: [
            HardEdgeMaskStroke(
              shape: shape,
              points: const [Offset(-8, 8), Offset(72, 8), Offset(104, 8)],
              size: 5,
              isEraser: false,
            ),
          ],
          baseMasks: const [],
          additionalRects: const [],
        ),
      );
      for (var x = 0; x < raster.width; x++) {
        expect(
          [
            for (var y = 0; y < raster.height; y++)
              if (raster.mask[y * raster.width + x] != 0) y,
          ],
          [6, 7, 8, 9, 10],
          reason: 'column $x',
        );
      }
    });

    test('$shape keeps one-pixel fast curves and clipped lines connected', () {
      final raster = HardEdgeMaskExporter.exportRaster(
        HardEdgeMaskExportInput(
          width: 96,
          height: 48,
          strokes: [
            HardEdgeMaskStroke(
              shape: shape,
              points: const [Offset(-8, 38), Offset(78, 1), Offset(100, 38)],
              size: 1,
              isEraser: false,
            ),
          ],
          baseMasks: const [],
          additionalRects: const [],
        ),
      );
      for (var x = 0; x < raster.width; x++) {
        expect(
          [for (var y = 0; y < raster.height; y++) raster.mask[y * 96 + x]],
          contains(1),
          reason: 'gap at column $x',
        );
      }
    });
  }

  test('odd square sizes cover exactly their width at integer coordinates', () {
    final raster = HardEdgeMaskExporter.exportRaster(
      const HardEdgeMaskExportInput(
        width: 16,
        height: 16,
        strokes: [
          HardEdgeMaskStroke(
            points: [Offset(8, 8)],
            size: 5,
            shape: BrushShape.square,
            isEraser: false,
          ),
        ],
        baseMasks: [],
        additionalRects: [],
      ),
    );
    expect(raster.mask.where((value) => value == 1), hasLength(25));
    expect(raster.mask[6 * 16 + 6], 1);
    expect(raster.mask[10 * 16 + 10], 1);
    expect(raster.mask[11 * 16 + 10], 0);
  });

  test('pastes an offset base mask before drawing strokes', () async {
    final base = img.Image(width: 2, height: 2, numChannels: 4);
    img.fill(base, color: img.ColorRgba8(0, 0, 0, 0));
    base.setPixelRgba(0, 0, 255, 255, 255, 255);

    final bytes = await HardEdgeMaskExporter.exportAsync(
      HardEdgeMaskExportInput(
        width: 6,
        height: 6,
        strokes: const [],
        baseMasks: [
          HardEdgeMaskBaseImage(
            bytes: Uint8List.fromList(img.encodePng(base)),
            offsetX: 2,
            offsetY: 3,
          ),
        ],
        additionalRects: const [],
      ),
    );

    final mask = img.decodeImage(bytes)!;
    expect(mask.getPixel(2, 3).r, equals(255));
    expect(mask.getPixel(1, 3).r, equals(0));
  });

  test('draws additional mask rects after eraser strokes', () async {
    final bytes = await HardEdgeMaskExporter.exportAsync(
      const HardEdgeMaskExportInput(
        width: 8,
        height: 6,
        strokes: [
          HardEdgeMaskStroke(
            points: [Offset(1, 1)],
            size: 5,
            isEraser: true,
          ),
        ],
        baseMasks: [],
        additionalRects: [Rect.fromLTWH(0, 0, 4, 4)],
      ),
    );

    final mask = img.decodeImage(bytes)!;
    expect(mask.getPixel(1, 1).r, equals(255));
    expect(mask.getPixel(4, 1).r, equals(0));
  });

  test('ordered operations preserve base and stroke order', () async {
    final basePixel = _singleWhitePixelPng();

    final bytes = await HardEdgeMaskExporter.exportAsync(
      HardEdgeMaskExportInput(
        width: 8,
        height: 6,
        strokes: const [],
        baseMasks: const [],
        additionalRects: const [],
        orderedOperations: [
          HardEdgeMaskBaseImageOperation(
            baseMask: HardEdgeMaskBaseImage(
              bytes: basePixel,
              offsetX: 2,
              offsetY: 2,
            ),
          ),
          const HardEdgeMaskStrokeOperation(
            stroke: HardEdgeMaskStroke(
              points: [Offset(2, 2), Offset(4, 2)],
              size: 3,
              isEraser: true,
            ),
          ),
          HardEdgeMaskBaseImageOperation(
            baseMask: HardEdgeMaskBaseImage(
              bytes: basePixel,
              offsetX: 4,
              offsetY: 2,
            ),
          ),
        ],
      ),
    );

    final mask = img.decodeImage(bytes)!;
    expect(mask.getPixel(2, 2).r, equals(0));
    expect(mask.getPixel(4, 2).r, equals(255));
  });

  test('draws three-point strokes with smoothed quadratic path semantics',
      () async {
    final bytes = await HardEdgeMaskExporter.exportAsync(
      const HardEdgeMaskExportInput(
        width: 22,
        height: 14,
        strokes: [
          HardEdgeMaskStroke(
            points: [Offset(2, 10), Offset(10, 2), Offset(18, 10)],
            size: 3,
            isEraser: false,
          ),
        ],
        baseMasks: [],
        additionalRects: [],
      ),
    );

    final mask = img.decodeImage(bytes)!;
    expect(mask.getPixel(9, 5).r, equals(255));
    expect(mask.getPixel(10, 2).r, equals(0));
  });

  test('CPU exporter matches the expected hard-edge canvas semantics',
      () async {
    final bytes = await HardEdgeMaskExporter.exportAsync(
      const HardEdgeMaskExportInput(
        width: 12,
        height: 12,
        strokes: [
          HardEdgeMaskStroke(
            points: [Offset(2, 6), Offset(9, 6)],
            size: 3,
            isEraser: false,
          ),
        ],
        baseMasks: [],
        additionalRects: [Rect.fromLTWH(0, 0, 2, 2)],
      ),
    );

    final mask = img.decodeImage(bytes)!;
    expect(mask.getPixel(0, 0).r, equals(255));
    expect(mask.getPixel(2, 6).r, equals(255));
    expect(mask.getPixel(9, 6).r, equals(255));
    expect(mask.getPixel(11, 11).r, equals(0));
  });

  test('Layer exports hard-edge mask DTOs in canvas order', () async {
    final layer = Layer();
    addTearDown(layer.dispose);

    await layer.setBaseImage(_singleWhitePixelPng());
    layer.addStroke(
      StrokeData(
        points: const [Offset(2, 2), Offset(5, 2)],
        size: 3,
        color: const Color(0xFFFFFFFF),
        opacity: 1,
        hardness: 1,
        isEraser: true,
      ),
    );

    final baseMask = layer.toHardEdgeBaseMask();
    expect(baseMask, isNotNull);
    expect(baseMask!.offsetX, equals(0));
    expect(baseMask.offsetY, equals(0));
    expect(layer.baseImageOffset, Offset.zero);
    final originalFirstByte = layer.baseImageBytes!.first;
    baseMask.bytes[0] = originalFirstByte == 0 ? 1 : 0;
    expect(layer.baseImageBytes!.first, equals(originalFirstByte));

    final strokes = layer.toHardEdgeMaskStrokes();
    expect(strokes, hasLength(1));
    expect(strokes.single.points, const [Offset(2, 2), Offset(5, 2)]);
    expect(strokes.single.size, equals(3));
    expect(strokes.single.isEraser, isTrue);

    final operations = layer.toHardEdgeMaskOperations();
    expect(operations, hasLength(2));
    expect(operations.first, isA<HardEdgeMaskBaseImageOperation>());
    expect(operations.last, isA<HardEdgeMaskStrokeOperation>());
  });

  test('ImageExporterNew routes hard-edge layer masks through CPU exporter',
      () async {
    final layerManager = LayerManager();
    addTearDown(layerManager.dispose);
    final layer = layerManager.addLayer();
    layer.addStroke(
      StrokeData(
        points: const [Offset(2, 6), Offset(9, 6)],
        size: 3,
        color: const Color(0xFFFFFFFF),
        opacity: 1,
        hardness: 1,
      ),
    );

    final exported = await ImageExporterNew.exportMaskFromLayers(
      layerManager.layers,
      const Rect.fromLTWH(0, 0, 12, 12),
      forceHardEdges: true,
      additionalMaskRects: const [Rect.fromLTWH(0, 0, 2, 2)],
      preferCpuHardEdgeExport: true,
    );
    final expected = await HardEdgeMaskExporter.exportAsync(
      const HardEdgeMaskExportInput(
        width: 12,
        height: 12,
        strokes: [],
        baseMasks: [],
        additionalRects: [Rect.fromLTWH(0, 0, 2, 2)],
        orderedOperations: [
          HardEdgeMaskStrokeOperation(
            stroke: HardEdgeMaskStroke(
              points: [Offset(2, 6), Offset(9, 6)],
              size: 3,
              isEraser: false,
            ),
          ),
        ],
      ),
    );

    final exportedMask = img.decodeImage(exported)!;
    final expectedMask = img.decodeImage(expected)!;
    expect(_redAt(exportedMask, 0, 0), equals(_redAt(expectedMask, 0, 0)));
    expect(_redAt(exportedMask, 2, 6), equals(_redAt(expectedMask, 2, 6)));
    expect(_redAt(exportedMask, 9, 6), equals(_redAt(expectedMask, 9, 6)));
    expect(_redAt(exportedMask, 11, 11), equals(_redAt(expectedMask, 11, 11)));
  });

  test(
    'ImageExporterNew CPU export preserves base mask black and transparency',
    () async {
      final layerManager = LayerManager();
      addTearDown(layerManager.dispose);

      final strokeLayer = layerManager.addLayer();
      strokeLayer.addStroke(
        StrokeData(
          points: const [Offset(0, 0.5), Offset(2.5, 0.5)],
          size: 2,
          color: const Color(0xFFFFFFFF),
          opacity: 1,
          hardness: 1,
        ),
      );

      final importedMaskLayer = layerManager.addLayer();
      await importedMaskLayer.setBaseImage(_blackWhiteTransparentPng());

      final cpuExported = await ImageExporterNew.exportMaskFromLayers(
        layerManager.layers,
        const Rect.fromLTWH(0, 0, 4, 2),
        forceHardEdges: true,
        preferCpuHardEdgeExport: true,
      );
      final canvasExported = await ImageExporterNew.exportMaskFromLayers(
        layerManager.layers,
        const Rect.fromLTWH(0, 0, 4, 2),
        forceHardEdges: true,
        preferCpuHardEdgeExport: false,
      );

      final cpuMask = img.decodeImage(cpuExported)!;
      final canvasMask = img.decodeImage(canvasExported)!;
      expect(_redAt(canvasMask, 0, 0), equals(0));
      expect(_redAt(canvasMask, 1, 0), equals(255));
      expect(_redAt(canvasMask, 2, 0), equals(255));
      expect(_redAt(cpuMask, 0, 0), equals(_redAt(canvasMask, 0, 0)));
      expect(_redAt(cpuMask, 1, 0), equals(_redAt(canvasMask, 1, 0)));
      expect(_redAt(cpuMask, 2, 0), equals(_redAt(canvasMask, 2, 0)));
    },
  );

  test('ImageExporterNew Canvas fallback honors base mask layer offsets',
      () async {
    final layerManager = LayerManager();
    addTearDown(layerManager.dispose);
    final layer = layerManager.addLayer();
    await layer.setBaseImage(_singleWhitePixelPng());
    layer.setBaseImageOffset(const Offset(3, 2));

    final exported = await ImageExporterNew.exportMaskFromLayers(
      layerManager.layers,
      const Rect.fromLTWH(0, 0, 8, 8),
      forceHardEdges: true,
      preferCpuHardEdgeExport: false,
    );

    final mask = img.decodeImage(exported)!;
    expect(_redAt(mask, 0, 0), equals(0));
    expect(_redAt(mask, 3, 2), equals(255));
  });

  test('ImageExporterNew keeps Canvas fallback for selection paths', () async {
    final layerManager = LayerManager();
    addTearDown(layerManager.dispose);
    final selectionPath = Path()..addRect(const Rect.fromLTWH(10, 10, 1, 1));

    final exported = await ImageExporterNew.exportMaskFromLayers(
      layerManager.layers,
      const Rect.fromLTWH(0, 0, 12, 12),
      selectionPath: selectionPath,
      forceHardEdges: true,
      additionalMaskRects: const [Rect.fromLTWH(0, 0, 2, 2)],
      preferCpuHardEdgeExport: true,
    );

    final mask = img.decodeImage(exported)!;
    expect(_redAt(mask, 0, 0), equals(255));
    expect(_redAt(mask, 10, 10), equals(255));
    expect(_redAt(mask, 11, 11), equals(0));
  });
}

Uint8List _singleWhitePixelPng() {
  final base = img.Image(width: 1, height: 1, numChannels: 4);
  base.setPixelRgba(0, 0, 255, 255, 255, 255);
  return Uint8List.fromList(img.encodePng(base));
}

Uint8List _blackWhiteTransparentPng() {
  final base = img.Image(width: 3, height: 1, numChannels: 4);
  base.setPixelRgba(0, 0, 0, 0, 0, 255);
  base.setPixelRgba(1, 0, 255, 255, 255, 255);
  base.setPixelRgba(2, 0, 0, 0, 0, 0);
  return Uint8List.fromList(img.encodePng(base));
}

int _redAt(img.Image image, int x, int y) => image.getPixel(x, y).r.toInt();
