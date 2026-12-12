// AutoEq parametric profiles derived from oratory1990 measurements.
// See THIRD_PARTY_NOTICES.md for source and license.

extension HeadphoneEQPreset {
    static let builtIn: [HeadphoneEQPreset] = [
        ("akg-k371", "AKG K371", """
        Preamp: -5.6 dB
        Filter 1: ON LSC Fc 105 Hz Gain -2.7 dB Q 0.70
        Filter 2: ON PK Fc 182 Hz Gain -2.3 dB Q 1.23
        Filter 3: ON PK Fc 4038 Hz Gain 5.0 dB Q 3.60
        Filter 4: ON PK Fc 67 Hz Gain 3.1 dB Q 1.41
        Filter 5: ON PK Fc 1066 Hz Gain -0.8 dB Q 2.57
        Filter 6: ON HSC Fc 10000 Hz Gain 2.4 dB Q 0.70
        Filter 7: ON PK Fc 5564 Hz Gain -1.6 dB Q 3.89
        Filter 8: ON PK Fc 4232 Hz Gain 0.9 dB Q 5.03
        Filter 9: ON PK Fc 524 Hz Gain 0.3 dB Q 1.66
        Filter 10: ON PK Fc 2048 Hz Gain 0.5 dB Q 4.67
        """),
        ("sennheiser-hd600", "Sennheiser HD 600", """
        Preamp: -6.3 dB
        Filter 1: ON LSC Fc 105 Hz Gain 6.5 dB Q 0.70
        Filter 2: ON PK Fc 125 Hz Gain -2.7 dB Q 0.55
        Filter 3: ON PK Fc 8445 Hz Gain 3.3 dB Q 1.61
        Filter 4: ON PK Fc 522 Hz Gain 0.7 dB Q 1.02
        Filter 5: ON PK Fc 1298 Hz Gain -1.2 dB Q 2.14
        Filter 6: ON HSC Fc 10000 Hz Gain -3.1 dB Q 0.70
        Filter 7: ON PK Fc 3158 Hz Gain -1.8 dB Q 3.67
        Filter 8: ON PK Fc 2166 Hz Gain 0.9 dB Q 3.32
        Filter 9: ON PK Fc 6639 Hz Gain 2.2 dB Q 5.82
        Filter 10: ON PK Fc 5433 Hz Gain -1.2 dB Q 5.70
        """),
        ("sennheiser-hd650", "Sennheiser HD 650", """
        Preamp: -6.1 dB
        Filter 1: ON LSC Fc 105 Hz Gain 6.4 dB Q 0.70
        Filter 2: ON PK Fc 8800 Hz Gain 5.1 dB Q 1.42
        Filter 3: ON PK Fc 118 Hz Gain -3.1 dB Q 0.50
        Filter 4: ON PK Fc 37 Hz Gain 0.7 dB Q 3.96
        Filter 5: ON PK Fc 3169 Hz Gain -1.7 dB Q 3.89
        Filter 6: ON HSC Fc 10000 Hz Gain -2.1 dB Q 0.70
        Filter 7: ON PK Fc 1227 Hz Gain -1.2 dB Q 2.53
        Filter 8: ON PK Fc 2055 Hz Gain 1.2 dB Q 3.23
        Filter 9: ON PK Fc 587 Hz Gain 0.4 dB Q 1.19
        Filter 10: ON PK Fc 5332 Hz Gain -1.1 dB Q 5.75
        """),
        ("sony-wh1000xm4", "Sony WH-1000XM4", """
        Preamp: -6.1 dB
        Filter 1: ON LSC Fc 105 Hz Gain -4.2 dB Q 0.70
        Filter 2: ON PK Fc 143 Hz Gain -5.2 dB Q 1.10
        Filter 3: ON PK Fc 2289 Hz Gain 6.1 dB Q 1.57
        Filter 4: ON PK Fc 56 Hz Gain 1.2 dB Q 1.19
        Filter 5: ON PK Fc 5144 Hz Gain -3.2 dB Q 6.00
        Filter 6: ON HSC Fc 10000 Hz Gain -1.0 dB Q 0.70
        Filter 7: ON PK Fc 407 Hz Gain 1.7 dB Q 3.14
        Filter 8: ON PK Fc 6715 Hz Gain 3.0 dB Q 5.99
        Filter 9: ON PK Fc 1007 Hz Gain 1.0 dB Q 3.41
        Filter 10: ON PK Fc 576 Hz Gain -1.2 dB Q 3.55
        """),
    ].compactMap { id, name, text in
        try? HeadphoneEQImport.parse(text, id: id, name: name)
    }
}
