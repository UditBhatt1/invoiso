class CompanyInfo {
  final int? id;
  final String name;
  final String address;
  final String phone;
  final String email;
  final String website;
  final String gstin;
  final String panNumber;
  final String fssaiCode;
  final String country;

  CompanyInfo({
    this.id,
    required this.name,
    required this.address,
    required this.phone,
    required this.email,
    required this.website,
    required this.gstin,
    this.panNumber = '',
    this.fssaiCode = '',
    this.country = 'India',
  });

  factory CompanyInfo.fromMap(Map<String, dynamic> map) {
    return CompanyInfo(
      id: map['id'],
      name: map['name'] ?? '',
      address: map['address'] ?? '',
      phone: map['phone'] ?? '',
      email: map['email'] ?? '',
      website: map['website'] ?? '',
      gstin: map['gstin'] ?? '',
      panNumber: map['pan_number'] ?? '',
      fssaiCode: map['fssai_code'] ?? '',
      country: map['country'] ?? 'India',
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'name': name,
      'address': address,
      'phone': phone,
      'email': email,
      'website': website,
      'gstin': gstin,
      'pan_number': panNumber,
      'fssai_code': fssaiCode,
      'country': country,
    };
  }
}

/// Hides the legacy starter profile fields at render time without changing
/// the saved profile. Other values, including partially completed profiles,
/// stay available to the template and its visibility settings.
CompanyInfo? companyForPrinting(CompanyInfo? company) {
  if (company == null) return null;
  String field(String value, [Set<String> placeholders = const {}]) {
    final trimmed = value.trim();
    return placeholders
            .contains(trimmed.toLowerCase().replaceAll(RegExp(r'\s+'), ' '))
        ? ''
        : trimmed;
  }

  return CompanyInfo(
    id: company.id,
    name: field(company.name, {'your company name', 'your company'}),
    address:
        field(company.address, {'123 street city, state 12345', 'your city'}),
    phone: field(company.phone, {'9876543210', '123-456-7890'}),
    email: field(company.email, {'info@yourcompany.com'}),
    website: field(company.website, {'www.yourcompany.com'}),
    gstin: field(company.gstin),
    panNumber: field(company.panNumber),
    fssaiCode: field(company.fssaiCode),
    country: company.country.trim(),
  );
}
