import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:invoiso/services/bluetooth_thermal_printer.dart';
import 'package:printing/printing.dart';

const escPosInitialize = [0x1b, 0x40];
const escPosFeed = [0x0a, 0x1b, 0x64, 2];

/// Encodes row-major monochrome pixels in bands to limit command payload size.
Uint8List encodeThermalRaster(img.Image image, RasterCommand command) {
  final bytes = BytesBuilder();
  final stride = (image.width + 7) ~/ 8;
  const bandHeight = 96;
  for (var top = 0; top < image.height; top += bandHeight) {
    final rows = math.min(bandHeight, image.height - top);
    final pixels = Uint8List(stride * rows);
    for (var y = 0; y < rows; y++) {
      for (var x = 0; x < image.width; x++) {
        final pixel = image.getPixel(x, top + y);
        // Composite transparent pixels over white paper before thresholding.
        if ((1 - pixel.luminanceNormalized) * pixel.aNormalized > 0.45) {
          pixels[y * stride + x ~/ 8] |= 0x80 >> (x % 8);
        }
      }
    }
    if (command == RasterCommand.gsV0) {
      bytes.add([0x1d, 0x76, 0x30, 0, stride & 0xff, stride >> 8, rows, 0]);
      bytes.add(pixels);
    } else {
      final length = pixels.length + 10;
      // Function 112 takes width in dots. Function 50 prints the stored band.
      bytes.add([
        0x1d,
        0x28,
        0x4c,
        length & 0xff,
        length >> 8,
        48,
        112,
        48,
        1,
        1,
        49,
        image.width & 0xff,
        image.width >> 8,
        rows,
        0,
      ]);
      bytes.add(pixels);
      bytes.add([0x1d, 0x28, 0x4c, 2, 0, 48, 50]);
    }
  }
  return bytes.takeBytes();
}

Uint8List thermalRasterTest(AndroidPrinterPreferences preferences) {
  final image = img.Image(width: preferences.printableDots, height: 56);
  img.fill(image, color: img.ColorRgb8(255, 255, 255));
  final black = img.ColorRgb8(0, 0, 0);
  img.drawRect(image, x1: 0, y1: 0, x2: image.width - 1, y2: 55, color: black);
  img.drawString(image, 'Raster test',
      font: img.arial14, x: 6, y: 6, color: black);
  img.drawString(image, '${image.width} dots',
      font: img.arial14, x: 6, y: 28, color: black);
  return (BytesBuilder()
        ..add(escPosInitialize)
        ..add(encodeThermalRaster(image, preferences.rasterCommand))
        ..add(escPosFeed))
      .takeBytes();
}

/// Renders the existing roll PDF at the head's printable width, removing the
/// outer PDF margins while leaving a small gutter on each side.
Future<Uint8List> rasterizeThermalPdf(
  Uint8List pdf, {
  required double printableWidthPoints,
  required int printableDots,
  required RasterCommand command,
}) async {
  final dpi = 72 * printableDots / printableWidthPoints;
  final output = BytesBuilder()..add(escPosInitialize);
  var pages = 0;
  await for (final page in Printing.raster(pdf, dpi: dpi)) {
    if (page.width < printableDots || page.height < 1) {
      throw StateError('Unexpected thermal PDF raster size.');
    }
    final image = img.Image.fromBytes(
      width: page.width,
      height: page.height,
      bytes: page.pixels.buffer,
      bytesOffset: page.pixels.offsetInBytes,
      order: img.ChannelOrder.rgba,
    );
    final printable = img.copyCrop(image,
        x: (image.width - printableDots) ~/ 2,
        y: 0,
        width: printableDots,
        height: image.height);
    output.add(encodeThermalRaster(printable, command));
    pages++;
  }
  if (pages == 0) throw StateError('The thermal PDF produced no image.');
  output.add(escPosFeed);
  return output.takeBytes();
}
