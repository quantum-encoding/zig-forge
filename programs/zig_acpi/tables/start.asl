/* Devices for src/test_run.zig: in which order _REG, _STA and _INI run. iasl -oa -p start start.asl */
DefinitionBlock ("", "DSDT", 2, "ZFORGE", "START", 1)
{
    Method (_INI) { Debug = "root" }
    Scope (_SB)
    {
        Method (_INI) { Debug = "sb" }
        Device (PCI0)
        {
            Name (_HID, EisaId ("PNP0A08"))
            Name (_ADR, 0)
            Name (_BBN, 0x40)
            Name (_SEG, 1)
            Method (_INI) { Debug = "pci" }
            Method (_REG, 2) { If (Arg0 == 2) { Debug = "pci reg" } }
            OperationRegion (HOST, PCI_Config, 0, 0x100)
            Device (BRDG)
            {
                Name (_ADR, 0x001C0003)
                Device (CARD)
                {
                    Name (_ADR, 0x00000001)
                    OperationRegion (CFG, PCI_Config, 0x40, 4)
                    Field (CFG, DWordAcc, NoLock, Preserve) { REG0, 32 }
                    Method (_REG, 2) { Debug = "card reg" }
                    Method (_STA) { Return (0x0F) }
                    Method (_INI) { Debug = "card" }
                }
            }
            Device (ASKS)
            {
                Method (_ADR) { Return (0x00030000) }
                OperationRegion (CFG, PCI_Config, 0, 4)
            }
        }
        Device (GONE)
        {
            Method (_STA) { Return (0) }
            Method (_INI) { Debug = "gone" }
            Device (INNR) { Method (_INI) { Debug = "in gone" } }
        }
        Device (HALF)
        {
            Method (_STA) { Return (8) }
            Method (_INI) { Debug = "half" }
            Device (INNR) { Method (_INI) { Debug = "in half" } }
        }
        Device (FAIL)
        {
            Method (_STA) { Return (0x0F) }
            Method (_INI) { Local0 = 1 / Zero }
        }
        Device (SLOW) { Method (_INI) { Sleep (10) Debug = "slow" } }
        Device (EC0) { Method (_REG, 2) { Debug = "ec reg" } OperationRegion (ERAM, EmbeddedControl, 0, 0xFF) }
    }
}
