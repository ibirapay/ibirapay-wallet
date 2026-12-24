// What the user reads when a send throws: a clear sentence, the technical text small beneath it.
import 'package:breez_sdk_spark_flutter/breez_sdk_spark.dart' as breez;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/onchain.dart' show UnconfirmedSend;
import 'package:wallet/send_sheet.dart';
import 'package:wallet/theme.dart';

void main() {
  test('Spark insufficient funds is explained and says nothing was sent; the raw text goes to the detail', () {
    final (msg, detail) = sendFailure(const breez.SdkError.sparkError('Tree service error: insufficient funds'));
    expect(msg, contains('Nada foi enviado'));
    expect(msg, isNot(contains('SdkError')));
    expect(detail, contains('insufficient funds'));
    expect(sendFailure(const breez.SdkError.insufficientFunds()).$1, contains('Nada foi enviado'));
  });

  test('an unknown failure never claims that nothing was sent', () {
    final (msg, detail) = sendFailure(Exception('boom'));
    expect(msg, contains('Confira o histórico'));
    expect(msg, isNot(contains('Nada foi enviado')));
    expect(detail, contains('boom'));
    expect(sendFailure(const breez.SdkError.sparkError('something else')).$1, contains('Confira o histórico'));
    // the provider's own text may contain the same words: after the funds are locked that is NOT a refusal before sending
    expect(sendFailure(const breez.SdkError.sparkError('Service error: service provider error: graphql error: insufficient funds')).$1, contains('Confira o histórico'));
    expect(sendFailure(const breez.SdkError.sparkError('Service error: insufficient funds')).$1, contains('Nada foi enviado'));
  });

  test('a failed voucher redeem is not called a send', () {
    final (msg, detail) = sendFailure(const breez.SdkError.insufficientFunds(), redeem: true);
    expect(msg, contains('resgatar o voucher'));
    expect(msg, isNot(contains('envio')));
    expect(msg, isNot(contains('Nada foi enviado')));
    expect(detail, isNotEmpty);
  });

  test('a refusal on a RESUMED on-chain send stays unconfirmed: it never reaches the "nothing was sent" text', () {
    const refused = breez.SdkError.insufficientFunds();
    expect(onchainRefusal(refused, resumed: false), same(refused)); // first attempt: a plain failure
    final resumed = onchainRefusal(refused, resumed: true);
    expect(resumed, isA<UnconfirmedSend>()); // the retry says nothing about the earlier attempt
  });

  testWidgets('a long address in a RowKV never touches its label (the "Parasurly..." of the send sheet)', (t) async {
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox(width: 360, child: RowKV('Para', 'sampleuser35@walletofsatoshi.com', wrap: true)))));
    final gap = t.getTopLeft(find.text('sampleuser35@walletofsatoshi.com')).dx - t.getTopRight(find.text('Para')).dx;
    expect(gap, greaterThanOrEqualTo(12));
  });
}
