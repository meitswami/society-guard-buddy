class GuardSession {
  const GuardSession({
    required this.guardId,
    required this.name,
    this.loginTime,
  });

  final String guardId;
  final String name;
  final String? loginTime;
}
