# Choir Master iOS – koodianalyysi ja julkaisuvalmius 10.12.2026

**Julkaisun kannalta tärkeimmät avoimet kohdat ovat Tiedostot-tuonnin palautuminen jumista ja äänireitityksen varmistus fyysisellä iPhonella.** Stereoviennin ja harjoitteluäänien poissulun perustoiminnoille on regressiotestit. Katselmus koskee commitin `da4e8ba` päälle tehtyjä työpuun muutoksia, mukaan lukien AnalysisLabin iOS-jatkuvuuskoe. Projektin versionumero on 1.0.1, koontinumero 2 ja sovelluskohteen vähimmäisversio iOS 17.

## Osa 1 – Koodianalyysi

### P2 – Jumittunut tiedostopalvelu voi estää seuraavan tuonnin ja äänityksen

**Havainto.** Tuonti koordinoi tiedoston lukemisen synkronisella `NSFileCoordinator`-kutsulla taustatehtävässä. Peruuta merkitsee tehtävän perutuksi. Peruutus tarkistetaan ennen koordinointia ja lukulohkojen välissä. Jos koordinointi tai yksittäinen luku jää odottamaan tiedostopalvelua, `importing` pysyy päällä, kunnes kutsu palaa. Näkymä estää sillä välin uuden tuonnin ja äänityksen. Tämä on lähdekoodista johdettu vikatilanne. Paikallisen tiedoston peruutustesti ei kata odottavaa tiedostopalvelua. [Tuonnin tilan vapautus](<Choir%20Master/RecordingManager.swift#L170>) · [Koordinointi ja lukusilmukka](<Choir%20Master/RecordingManager.swift#L209>) · [Näkymän estot](<Choir%20Master/RecordingView.swift#L26>)

**Korjausehdotus.** Erota tiedostopalvelun elinkaari käyttöliittymän tuontipyynnöstä. Peruuta koordinointi, kun mahdollista, ja rajaa odotus sekä samanaikaiset taustatyöt. Estä vanhentunutta pyyntöä julkaisemasta tiedostoa tai muuttamasta uuden pyynnön tilaa. Testaa viivytetty palveluntarjoaja ja uusi yritys heti peruutuksen jälkeen.

### P3 – Keskeytynyt tuonti voi jättää piilotiedoston tallennekansioon

**Havainto.** Normaalin peruutuksen ja virheen yhteydessä `defer` poistaa `.import-<UUID>.<pääte>`-tiedoston. Jos prosessi lopetetaan kopioinnin aikana, siivous ei ehdi ajaa. Kirjaston käynnistyspalautus etsii UUID-nimisiä äänitteitä ja sivuuttaa `.import-`-tiedostot. Pitkä kopio voi jäädä kuluttamaan levytilaa. [Tuonnin väliaikaistiedosto](<Choir%20Master/RecordingManager.swift#L209>) · [Käynnistyspalautus](<Choir%20Master/RecordingManager.swift#L102>)

**Korjausehdotus.** Siivoa sovelluksen omat keskeneräiset tuontitiedostot kirjaston alustuksessa ennen uusien tuontien sallimista. Varmista testillä, että tunnettu väliaikaistiedosto poistuu ja UUID-niminen palautuskelpoinen tallenne säilyy.

### P3 – Tuonti tarkistaa vain tiedoston alun ennen julkaisua kirjastoon

**Havainto.** Tuonti tarkistaa dekooderin ilmoittamat kanavat, näytetaajuuden ja keston sekä lukee enintään 4 096 näytekehyksen ensimmäisen lohkon. Myöhemmin ilmenevä dekoodausvirhe voi tulla vastaan vasta kuuntelussa tai analyysissä. Kokoraja tarkistetaan keston perusteella vasta koko tiedoston kopioinnin jälkeen. [Tuontitiedoston kopiointi ja validointi](<Choir%20Master/RecordingManager.swift#L220>)

**Korjausehdotus.** Hylkää selvästi liian suuri kopio jo kopioinnin aikana ja testaa kesken tiedoston vioittunut tallenne. Jos tuonnin halutaan takaavan toistettavuuden koko kestolta, dekoodaa tiedosto loppuun ennen kirjaston päivitystä ja näytä tarkistuksen eteneminen.

### P3 – Pitkän WAV-tallenteen välimuistiosuma lukee lähteen kokonaan

**Havainto.** Tuloksen avaaminen laskee lähdetiedoston SHA-256:n ennen välimuistin tarkistusta. Uusi analyysi laskee saman tiivisteen vielä uudelleen ennen tuloksen julkaisemista. Tämä suojaa tulosta lähdetiedoston muutoksilta. Suurilla WAV-tallenteilla välimuistiosuma maksaa silti yhden täyden tiedostoluvun, ja uuden analyysin käyttöliittymä voi näyttää 100 % ennen viimeisen tarkistuksen valmistumista. [Analyysin välimuisti ja eteneminen](<Choir%20Master/RecordingAnalysisStore.swift#L45>)

**Korjausehdotus.** Mittaa ensin avaamisviive ja levykuorma pitkällä laitetallenteella. Jos levy-I/O on merkittävä, harkitse sovelluksen omille muuttumattomille tiedostoille nopeaa identiteettitarkistusta ja säilytä sisältötiiviste varamenetelmänä. Varaa etenemisestä osuus lopputarkistukselle.

### Laitteella varmennettava – valittu mikrofoni ja kaiutinohjaus

Viritin ja tallennin pyytävät valittua tuloa ja tarkistavat toteutuneen reitin käynnistyksen yhteydessä. Tallennin lukee PCM-muodon lähtöarvot istunnolta ennen tallennuksen alkua. Kaiutinvalinta vaihtaa istunnon tarvittaessa `playAndRecord`-tilaan ja käyttää väliaikaista kaiutinohjausta. Simulaattorin istuntotesti ei kata varsinaista kaiutinohjausta, sillä järjestelmäkutsut rajataan järjestelmäistuntoon. On testattava, että USB-liitäntä ja reitin vaihto säilyttävät oikean tulon, neuvotellut kanavat ja odotetun ulostulon. Suora USB-kuulokeulostulon valinta puuttuu edelleen. [Istunnon reititys](<Choir%20Master/AudioSessionCoordinator.swift#L93>) · [Tallennusmuodon valinta](<Choir%20Master/RecordingManager.swift#L282>) · [Viritin](<Choir%20Master/LiveTuner.swift#L115>)

### Varmennetut vahvuudet ja analyysin rajat

- Stereovienti kopioi monon kahdelle kanavalle rajatuilla puskureilla. Regressiotesti vertaa molempien kanavien näytteitä lähteeseen ja varmistaa lähdetiedoston säilymisen. [Stereoviennin testi](<Choir%20MasterTests/ReliabilityTests.swift#L136>)
- Harjoitteluäänien poissulku estää päällekkäisten havaintoikkunoiden käytön ja vaikuttaa välimuistiavaimeen. Lyhyt poissulku voi silti sijaita 15 sekunnin analyysilohkossa, jossa ympäröivä aineisto riittää käyräpisteeseen. Synteettisessä iOS-viitteessä viiden sekunnin tauko tuotti yhden jakson ja 32 sekunnin tauko kaksi. Todellisen kuoron mittaustarkkuus on edelleen avoin. [Swift-analyysi](<Choir%20Master/RecordingPitchAnalysis.swift#L118>) · [Synteettinen jatkuvuuskoe](AnalysisLab/IOS_CONTINUITY_STUDY.json)
- Vanhat tallenneindeksit käyttävät oletuksena alkuperäistä M4A-polkua. Uusi kanavamäärä ja harjoitteluäänijaksot ovat valinnaisia metatietoja. [Tallenneindeksin dekoodaus](<Choir%20Master/RecordingStore.swift#L50>)

## Osa 2 – Julkaisuvalmius

### Tekniset tarkistukset 10.12.2026

| Tarkistus | Tulos |
|---|---|
| XCTest iPhone 18 Pro / iOS 27.2 | 22 testiä läpäisi, 0 epäonnistumista. |
| Release-käännös yleiselle iOS-laitteelle | Onnistui arm64-laitteelle ilman allekirjoitusta. |
| Kieliresurssien tarkistus | Läpäisi. 31 kieltä × 123 perustekstiä sekä erilliset suomen ja englannin viritin- ja analyysitekstit. |
| AnalysisLabin Python-yksikkötestit | 29 testiä läpäisi. |
| Fyysinen iPhone ja USB | Avoin. Tarkista mikrofoni, stereo-WAV, mittarit, irrotus kesken äänityksen sekä ulostulovaihdot. |
| App Store -jakelu | Allekirjoitus, arkistointi, App Store Connectin paketointitarkistus ja koontinumeron saatavuus ovat avoimia. |

### Johtopäätös

Ennen julkaisuehdokkaan hyväksyntää toista tiedostopalvelun jumitilanne ja aja fyysisen laitteen äänireititystestit. Varmista lisäksi WAV-tallenteen kuuntelu ja jako USB-irrotuksen jälkeen. Sovellus käyttää iOS:n dekoodaamia tuontimuotoja. Androidin Ogg-tuonnille ei vielä ole iOS-vastinetta.

## Korjausten jälkitarkistus 10.12.2026

- **Tiedostopalvelun odotus.** Peruutus tai 30 sekuntia ilman etenemistä vapauttaa tuontitilan. Vanhentunut työ voi viimeistellä oman väliaikaistiedostonsa siivouksen. Vain aktiivinen pyyntö voi julkaista tallenteen. Enintään kaksi lukutyötä voi olla yhtä aikaa kesken.
- **Tuonnin tiedostot.** Käynnistys siivoaa sovelluksen omat keskeneräiset kopiot. Kopiointi valvoo 8 GiB:n tiedostorajaa, ja ääniraita dekoodataan loppuun ennen kirjaston päivitystä.
- **Analyysivälimuisti.** Muuttumattoman tiedoston välimuistiosuma käyttää tiedostotunnistetta sekä nanosekunnin muutos- ja tilamuutosaikaleimoja. Sisältötiiviste tarkistaa muuttuneet ja vanhat tiedostot. Etenemisilmaisin varaa oman osuuden lopputarkistukselle.
- **Jatkuvuustutkimus.** Käyttöliittymä kertoo analyysilohkon voivan ylittää lyhyen tauon tai poissulun. Swift-testi kattaa lyhyen poissulun, jonka ympäriltä riittää havaintoja käyräpisteisiin. Tutkimuksen 5 ja 32 sekunnin tauot ovat testitapauksia. Segmentin nollaus määräytyy hyväksyttyjen käyräpisteiden välistä.

Fyysisen iPhonen USB- ja ulostulotestit sekä kuoroaineiston validointi ovat avoimia.

Jälkitarkistuksessa 24 XCTest-testiä, 29 AnalysisLab-testiä ja kaikki kahdeksan
synteettistä tutkimustapausta läpäisivät. Kieliresurssien tarkistus läpäisi.
Allekirjoittamaton arm64 Release -käännös onnistui uudelleen.
