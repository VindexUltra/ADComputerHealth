# CHANGELOG

[Български](#български) | [English](#english)

## Български

### 2.2.1 (2026-12-23)

- `-FindSoftware` казва и на кои машини програмата липсва. За всяко търсено име всяка машина е точно в една група: Намерена, Липсва или Не е проверена.
- Машина, чийто регистър не е прочетен изцяло, никога не се брои за "Липсва".
- `FindSoftware_<дата>.csv`: нови колони Резултат и Причина (Result и Reason на английски). Файлът вече има ред и за машините, на които програмата липсва или които не са проверени; преди имаше само намерените.
- HTML, "Намерен софтуер": три числа за всяка програма и списък на машините, на които липсва.
- Лог: `found on X of Y machines read` вместо `X of Y machines checked`; в HTML: "намерена на X от Y прочетени машини".
- Kerberos грешка 0x80090322 вече не получава втори опит; всички останали провали запазват досегашното поведение. Причината: грешката не е временна. Вторият опит не променяше резултата, а само удължаваше пускането. При търсене на софтуер машината е "Не е проверена" с причина "Kerberos 0x80090322, втори опит не е правен (грешката не е временна)".

### 2.2.0 (2026-12-14)

- Инсталиран софтуер от регистъра, само четене: `-Inventory`, `-FindSoftware`, `-SoftwareOnly` и `Software-Denylist.txt`.

### 2.1.3 (2026-12-08)

- `Start-ADComputerHealth.cmd`: пускане с двойно щракване.

### 2.1.2 (2026-11-30)

- Първа публична версия.

## English

### 2.2.1 (2026-12-23)

- `-FindSoftware` also says on which machines the program is missing. For every name each machine is in exactly one group: Found, Missing or Not checked.
- A machine whose registry was not read in full is never counted as "Missing".
- `FindSoftware_<date>.csv`: new columns Result and Reason (in Bulgarian in the Bulgarian report). The file now also has a row for the machines where the program is missing or that were not checked; before it had only the found ones.
- HTML, "Found software": three numbers for every program and the list of machines where it is missing.
- Log: `found on X of Y machines read` instead of `X of Y machines checked`; in the HTML: "found on X of Y computers read".
- The Kerberos error 0x80090322 no longer gets a second try; every other failure behaves as before. Why: the error is not temporary. The second try did not change the result, it only made the run longer. In a software search the machine is "Not checked" with the reason "Kerberos 0x80090322, no second try was made (the error is not temporary)".

### 2.2.0 (2026-12-14)

- Installed software from the registry, read only: `-Inventory`, `-FindSoftware`, `-SoftwareOnly` and `Software-Denylist.txt`.

### 2.1.3 (2026-12-08)

- `Start-ADComputerHealth.cmd`: start with a double click.

### 2.1.2 (2026-11-30)

- First public version.
