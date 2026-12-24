# Android Bluetooth thermal printing

A successful RFCOMM write and flush means Android accepted the bytes for transport. ESC/POS commands used here provide no acknowledgement that paper moved. The previous implementation closed the socket immediately after flushing. Early close, the printer's serial buffer, and ESC/POS command support are separate possibilities for a silent printer. Confirm each on the physical Ezo.

## Test on an Android phone

1. Install the signed release APK as an update to the existing Invoiso app. Keep the existing app installed to retain its data and settings.
2. Turn on the Ezo and pair it in Android Bluetooth settings. In Invoiso, open **Settings → Printer**, select **Bluetooth Classic (ESC/POS)**, grant **Nearby devices** access if prompted, then use **List paired devices** to select the Ezo. Choose **58 mm**.
3. Open **Advanced printer settings**. Run **Check connection**, then **Basic text test** once. The first action opens and closes the link. The second should print two short lines and feed the paper. Wait for the printer after each test.
4. Run **Raster image test** and **Standard receipt test** individually. The raster test should print a black frame with text and a dot-width label. Check both sides of the frame. The standard test exercises the formatted ESC/POS text encoder.
5. If the printer stays silent, copy the log via **View or copy diagnostics → Copy diagnostics**. Record which tests caused paper movement. In **Bluetooth transmission**, try one change at a time and use a diagnostic test to check it.
   - The defaults are secure RFCOMM, 512-byte chunks, 8 ms between chunks and 300 ms before close. For a slower transfer, try 128-byte chunks, 20 ms between chunks and 1,000 ms before close. Both delay fields accept zero.
   - Try **Insecure** RFCOMM if the secure connection fails or if a basic test stays silent. The same setting applies to the connection check and each test.
   - If the text test works and the raster test fails, try **GS ( L** in place of **GS v 0**, then run the raster test again. The setting also controls raster logos. Start with 384 printable dots for 58 mm and 576 for 80 mm. Enter the actual printhead width in dots if the printer specifications give a different value.
6. Choose **ESC/POS text** if the formatted text test prints well, or **ESC/POS raster image** if the raster test works better. Use a sample invoice to verify the complete receipt with Bluetooth on and Wi-Fi and mobile data off. Check a long invoice number, date and time, a partial company profile, multiple long item names, large totals and the centered footer. Reopen the app and verify the settings were retained.
7. For the system fallback, select **Android system print (PDF)**, choose the thermal paper size when printing the invoice, and select RawBT in the Android print sheet. The Android PDF preview also offers **Print PDF via Android**.

A transfer error after writing starts can mean partial output. Check the printer before manually sending another invoice. Invoiso sends each request once and keeps the selected mode until you change it.

Administrators can change **Thermal receipt footer** in **Invoice Settings → General**. A blank saved value hides the footer message. A previously configured thank-you note remains the thermal footer until this separate setting is saved.

## Software and device coverage

For the signed Android release candidate (4.6.1, build 3), the Flutter suite passed 800 tests and skipped one that requires local marketplace fixtures. The template engine suite passed all 40 tests. Automated checks cover persisted settings, job locking, explicit print recovery, copyable diagnostics, raw and raster byte formats, and thermal PDF generation at 58 mm and 80 mm.

Rendered PDF samples at both widths showed wrapped invoice numbers and item names, separate dates, right-aligned large amounts, a partial company profile, and the centered footer. Flutter analysis reported three existing type errors in the legacy product screen and one existing unused declaration in the legacy PDF settings screen.

Android RFCOMM compatibility, paper movement, raster firmware support, and successful printing of an actual invoice remain device checks.

## Final Android build checks

- Open **Dashboard → Recent Documents → More actions → Print** on a finalized document. Confirm it uses the saved printing method. Check that Download PDF and Delete are still available where your role permits them.
- Turn off Bluetooth and request a print. Choose **Cancel** first, then repeat and explicitly choose **Use System Printing**. After leaving the Android print sheet, check that Bluetooth and the remembered printer are still selected in Invoiso.
- Turn Bluetooth back on and print one receipt on the Ezo. Verify the footer and check the diagnostic log. If a transfer is interrupted, inspect the paper before choosing Retry or Use System Printing.
- On a fresh test installation, go through setup with large system text and rotate during a step. Check that the step content and Back, Skip, and Next can be reached. On an existing installation, open the Products and Customers metric cards and confirm they still open filtered results.
- Export a finalized document as A4 and as a thermal PDF. Check the company details, logo, customer footer, and absence of an Invoiso promotional line.

## Payment QR checks for the Android v1.1 update

1. In **Company Info → Payment Settings**, enable **Show QR Code on Invoices**. Select **Generate from UPI ID**, configure a test payee you control, and save. With a finalized unpaid INR invoice, export an **A4** PDF. Scan the QR in a UPI app and verify the payee and prefilled amount. Close the payment screen without confirming.
2. Record a partial payment on a test invoice and print or export it again. Verify that the generated QR requests the remaining balance. Check a fully paid or declined invoice for the absence of a payment QR.
3. Select **Upload QR images**, save a permanent QR, and export an A4 PDF. Scan the image to verify the recipient. Compare the printed outstanding amount with the invoice. The uploaded QR retains whatever amount, if any, its creator encoded.
4. On the paired **Ezo 58 mm** printer, print one generated QR and one uploaded QR in **ESC/POS text** mode. Check that each QR is centered above the thank-you footer, then scan each. Repeat in **ESC/POS raster image** mode. Verify recipient and amount on screen without completing a payment.
5. Export a thermal PDF through Android system printing and compare its QR placement with the receipt. If you have access to an 80 mm printer, repeat on that width.
6. Disable **Show QR Code on Invoices**, print a receipt, and export an A4 PDF. Check that the QR section disappears and the rest of the document prints as expected.
