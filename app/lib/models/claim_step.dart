enum ClaimStep {
  linkWallet('Link Wallet'),
  accountType('Account Type'),
  userInputs('Call Data'),
  confirmation('Confirmation'),
  instructions('Submission');

  const ClaimStep(this.title);

  final String title;

  static const first = 0;
  static final last = ClaimStep.values.length - 1;
}
