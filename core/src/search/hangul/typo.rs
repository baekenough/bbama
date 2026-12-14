//! 한/영 오타 변환 (2-set / 두벌식 layout).
//!
//! - `dkssudgktpdy` (Korean typed while the input source was English) -> `안녕하세요`
//! - `ㅗ디ㅣㅐ` (English typed while the input source was Korean) -> `hello`
//!
//! Rows are only offered automatically when the conversion looks intentional (see [`evaluate`]);
//! the prefixes `한영 ` / `ko ` force a conversion.

use std::collections::HashSet;
use std::sync::OnceLock;

/// One result row: (expression shown in grey, converted text that Enter copies).
pub type TypoRow = (String, String);

const CHO: [char; 19] = [
    'ㄱ', 'ㄲ', 'ㄴ', 'ㄷ', 'ㄸ', 'ㄹ', 'ㅁ', 'ㅂ', 'ㅃ', 'ㅅ', 'ㅆ', 'ㅇ', 'ㅈ', 'ㅉ', 'ㅊ', 'ㅋ', 'ㅌ', 'ㅍ', 'ㅎ',
];
const JUNG: [char; 21] = [
    'ㅏ', 'ㅐ', 'ㅑ', 'ㅒ', 'ㅓ', 'ㅔ', 'ㅕ', 'ㅖ', 'ㅗ', 'ㅘ', 'ㅙ', 'ㅚ', 'ㅛ', 'ㅜ', 'ㅝ', 'ㅞ', 'ㅟ', 'ㅠ', 'ㅡ', 'ㅢ', 'ㅣ',
];
/// Index 0 = no final consonant.
const JONG: [Option<char>; 28] = [
    None, Some('ㄱ'), Some('ㄲ'), Some('ㄳ'), Some('ㄴ'), Some('ㄵ'), Some('ㄶ'), Some('ㄷ'), Some('ㄹ'), Some('ㄺ'),
    Some('ㄻ'), Some('ㄼ'), Some('ㄽ'), Some('ㄾ'), Some('ㄿ'), Some('ㅀ'), Some('ㅁ'), Some('ㅂ'), Some('ㅄ'), Some('ㅅ'),
    Some('ㅆ'), Some('ㅇ'), Some('ㅈ'), Some('ㅊ'), Some('ㅋ'), Some('ㅌ'), Some('ㅍ'), Some('ㅎ'),
];

/// (key, jamo) for the 2-set layout. Shift only changes ㅂㅈㄷㄱㅅ -> ㅃㅉㄸㄲㅆ and ㅐㅔ -> ㅒㅖ;
/// other upper-case letters type the same jamo as lower case.
const KEYS: [(char, char); 26] = [
    ('q', 'ㅂ'), ('w', 'ㅈ'), ('e', 'ㄷ'), ('r', 'ㄱ'), ('t', 'ㅅ'), ('y', 'ㅛ'), ('u', 'ㅕ'), ('i', 'ㅑ'), ('o', 'ㅐ'),
    ('p', 'ㅔ'), ('a', 'ㅁ'), ('s', 'ㄴ'), ('d', 'ㅇ'), ('f', 'ㄹ'), ('g', 'ㅎ'), ('h', 'ㅗ'), ('j', 'ㅓ'), ('k', 'ㅏ'),
    ('l', 'ㅣ'), ('z', 'ㅋ'), ('x', 'ㅌ'), ('c', 'ㅊ'), ('v', 'ㅍ'), ('b', 'ㅠ'), ('n', 'ㅜ'), ('m', 'ㅡ'),
];
const SHIFT_KEYS: [(char, char); 7] = [
    ('Q', 'ㅃ'), ('W', 'ㅉ'), ('E', 'ㄸ'), ('R', 'ㄲ'), ('T', 'ㅆ'), ('O', 'ㅒ'), ('P', 'ㅖ'),
];
/// Compound vowels typed as two keys.
const VOWEL_PAIRS: [(char, char, char); 7] = [
    ('ㅗ', 'ㅏ', 'ㅘ'), ('ㅗ', 'ㅐ', 'ㅙ'), ('ㅗ', 'ㅣ', 'ㅚ'), ('ㅜ', 'ㅓ', 'ㅝ'), ('ㅜ', 'ㅔ', 'ㅞ'), ('ㅜ', 'ㅣ', 'ㅟ'),
    ('ㅡ', 'ㅣ', 'ㅢ'),
];
/// Double final consonants typed as two keys.
const JONG_PAIRS: [(char, char, char); 11] = [
    ('ㄱ', 'ㅅ', 'ㄳ'), ('ㄴ', 'ㅈ', 'ㄵ'), ('ㄴ', 'ㅎ', 'ㄶ'), ('ㄹ', 'ㄱ', 'ㄺ'), ('ㄹ', 'ㅁ', 'ㄻ'), ('ㄹ', 'ㅂ', 'ㄼ'),
    ('ㄹ', 'ㅅ', 'ㄽ'), ('ㄹ', 'ㅌ', 'ㄾ'), ('ㄹ', 'ㅍ', 'ㄿ'), ('ㄹ', 'ㅎ', 'ㅀ'), ('ㅂ', 'ㅅ', 'ㅄ'),
];

/// The 2,350 syllables of KS X 1001 (완성형), i.e. the syllables people actually write.
/// Used to tell real Korean (`안녕하세요`) from accidental syllables an English word produces (`dog` -> 앻).
const KSX1001_SYLLABLES: &str = "가각간갇갈갉갊감갑값갓갔강갖갗같갚갛개객갠갤갬갭갯갰갱갸갹갼걀걋걍걔걘걜거걱건걷걸걺검겁것겄겅겆겉겊겋게겐겔겜겝겟겠겡겨격겪견겯결겸겹겻겼경곁계곈곌곕곗고곡곤곧골곪곬곯곰곱곳공곶과곽관괄괆괌괍괏광괘괜괠괩괬괭괴괵괸괼굄굅굇굉교굔굘굡굣구국군굳굴굵굶굻굼굽굿궁궂궈궉권궐궜궝궤궷귀귁귄귈귐귑귓규균귤그극근귿글긁금급긋긍긔기긱긴긷길긺김깁깃깅깆깊까깍깎깐깔깖깜깝깟깠깡깥깨깩깬깰깸깹깻깼깽꺄꺅꺌꺼꺽꺾껀껄껌껍껏껐껑께껙껜껨껫껭껴껸껼꼇꼈꼍꼐꼬꼭꼰꼲꼴꼼꼽꼿꽁꽂꽃꽈꽉꽐꽜꽝꽤꽥꽹꾀꾄꾈꾐꾑꾕꾜꾸꾹꾼꿀꿇꿈꿉꿋꿍꿎꿔꿜꿨꿩꿰꿱꿴꿸뀀뀁뀄뀌뀐뀔뀜뀝뀨끄끅끈끊끌끎끓끔끕끗끙끝끼끽낀낄낌낍낏낑나낙낚난낟날낡낢남납낫났낭낮낯낱낳내낵낸낼냄냅냇냈냉냐냑냔냘냠냥너넉넋넌널넒넓넘넙넛넜넝넣네넥넨넬넴넵넷넸넹녀녁년녈념녑녔녕녘녜녠노녹논놀놂놈놉놋농높놓놔놘놜놨뇌뇐뇔뇜뇝뇟뇨뇩뇬뇰뇹뇻뇽누눅눈눋눌눔눕눗눙눠눴눼뉘뉜뉠뉨뉩뉴뉵뉼늄늅늉느늑는늘늙늚늠늡늣능늦늪늬늰늴니닉닌닐닒님닙닛닝닢다닥닦단닫달닭닮닯닳담답닷닸당닺닻닿대댁댄댈댐댑댓댔댕댜더덕덖던덛덜덞덟덤덥덧덩덫덮데덱덴델뎀뎁뎃뎄뎅뎌뎐뎔뎠뎡뎨뎬도독돈돋돌돎돐돔돕돗동돛돝돠돤돨돼됐되된될됨됩됫됴두둑둔둘둠둡둣둥둬뒀뒈뒝뒤뒨뒬뒵뒷뒹듀듄듈듐듕드득든듣들듦듬듭듯등듸디딕딘딛딜딤딥딧딨딩딪따딱딴딸땀땁땃땄땅땋때땍땐땔땜땝땟땠땡떠떡떤떨떪떫떰떱떳떴떵떻떼떽뗀뗄뗌뗍뗏뗐뗑뗘뗬또똑똔똘똥똬똴뙈뙤뙨뚜뚝뚠뚤뚫뚬뚱뛔뛰뛴뛸뜀뜁뜅뜨뜩뜬뜯뜰뜸뜹뜻띄띈띌띔띕띠띤띨띰띱띳띵라락란랄람랍랏랐랑랒랖랗래랙랜랠램랩랫랬랭랴략랸럇량러럭런럴럼럽럿렀렁렇레렉렌렐렘렙렛렝려력련렬렴렵렷렸령례롄롑롓로록론롤롬롭롯롱롸롼뢍뢨뢰뢴뢸룀룁룃룅료룐룔룝룟룡루룩룬룰룸룹룻룽뤄뤘뤠뤼뤽륀륄륌륏륑류륙륜률륨륩륫륭르륵른를름릅릇릉릊릍릎리릭린릴림립릿링마막만많맏말맑맒맘맙맛망맞맡맣매맥맨맬맴맵맷맸맹맺먀먁먈먕머먹먼멀멂멈멉멋멍멎멓메멕멘멜멤멥멧멨멩며멱면멸몃몄명몇몌모목몫몬몰몲몸몹못몽뫄뫈뫘뫙뫼묀묄묍묏묑묘묜묠묩묫무묵묶문묻물묽묾뭄뭅뭇뭉뭍뭏뭐뭔뭘뭡뭣뭬뮈뮌뮐뮤뮨뮬뮴뮷므믄믈믐믓미믹민믿밀밂밈밉밋밌밍및밑바박밖밗반받발밝밞밟밤밥밧방밭배백밴밸뱀뱁뱃뱄뱅뱉뱌뱍뱐뱝버벅번벋벌벎범법벗벙벚베벡벤벧벨벰벱벳벴벵벼벽변별볍볏볐병볕볘볜보복볶본볼봄봅봇봉봐봔봤봬뵀뵈뵉뵌뵐뵘뵙뵤뵨부북분붇불붉붊붐붑붓붕붙붚붜붤붰붸뷔뷕뷘뷜뷩뷰뷴뷸븀븃븅브븍븐블븜븝븟비빅빈빌빎빔빕빗빙빚빛빠빡빤빨빪빰빱빳빴빵빻빼빽뺀뺄뺌뺍뺏뺐뺑뺘뺙뺨뻐뻑뻔뻗뻘뻠뻣뻤뻥뻬뼁뼈뼉뼘뼙뼛뼜뼝뽀뽁뽄뽈뽐뽑뽕뾔뾰뿅뿌뿍뿐뿔뿜뿟뿡쀼쁑쁘쁜쁠쁨쁩삐삑삔삘삠삡삣삥사삭삯산삳살삵삶삼삽삿샀상샅새색샌샐샘샙샛샜생샤샥샨샬샴샵샷샹섀섄섈섐섕서석섞섟선섣설섦섧섬섭섯섰성섶세섹센셀셈셉셋셌셍셔셕션셜셤셥셧셨셩셰셴셸솅소속솎손솔솖솜솝솟송솥솨솩솬솰솽쇄쇈쇌쇔쇗쇘쇠쇤쇨쇰쇱쇳쇼쇽숀숄숌숍숏숑수숙순숟술숨숩숫숭숯숱숲숴쉈쉐쉑쉔쉘쉠쉥쉬쉭쉰쉴쉼쉽쉿슁슈슉슐슘슛슝스슥슨슬슭슴습슷승시식신싣실싫심십싯싱싶싸싹싻싼쌀쌈쌉쌌쌍쌓쌔쌕쌘쌜쌤쌥쌨쌩썅써썩썬썰썲썸썹썼썽쎄쎈쎌쏀쏘쏙쏜쏟쏠쏢쏨쏩쏭쏴쏵쏸쐈쐐쐤쐬쐰쐴쐼쐽쑈쑤쑥쑨쑬쑴쑵쑹쒀쒔쒜쒸쒼쓩쓰쓱쓴쓸쓺쓿씀씁씌씐씔씜씨씩씬씰씸씹씻씽아악안앉않알앍앎앓암압앗았앙앝앞애액앤앨앰앱앳앴앵야약얀얄얇얌얍얏양얕얗얘얜얠얩어억언얹얻얼얽얾엄업없엇었엉엊엌엎에엑엔엘엠엡엣엥여역엮연열엶엷염엽엾엿였영옅옆옇예옌옐옘옙옛옜오옥온올옭옮옰옳옴옵옷옹옻와왁완왈왐왑왓왔왕왜왝왠왬왯왱외왹왼욀욈욉욋욍요욕욘욜욤욥욧용우욱운울욹욺움웁웃웅워웍원월웜웝웠웡웨웩웬웰웸웹웽위윅윈윌윔윕윗윙유육윤율윰윱윳융윷으윽은을읊음읍읏응읒읓읔읕읖읗의읜읠읨읫이익인일읽읾잃임입잇있잉잊잎자작잔잖잗잘잚잠잡잣잤장잦재잭잰잴잼잽잿쟀쟁쟈쟉쟌쟎쟐쟘쟝쟤쟨쟬저적전절젊점접젓정젖제젝젠젤젬젭젯젱져젼졀졈졉졌졍졔조족존졸졺좀좁좃종좆좇좋좌좍좔좝좟좡좨좼좽죄죈죌죔죕죗죙죠죡죤죵주죽준줄줅줆줌줍줏중줘줬줴쥐쥑쥔쥘쥠쥡쥣쥬쥰쥴쥼즈즉즌즐즘즙즛증지직진짇질짊짐집짓징짖짙짚짜짝짠짢짤짧짬짭짯짰짱째짹짼쨀쨈쨉쨋쨌쨍쨔쨘쨩쩌쩍쩐쩔쩜쩝쩟쩠쩡쩨쩽쪄쪘쪼쪽쫀쫄쫌쫍쫏쫑쫓쫘쫙쫠쫬쫴쬈쬐쬔쬘쬠쬡쭁쭈쭉쭌쭐쭘쭙쭝쭤쭸쭹쮜쮸쯔쯤쯧쯩찌찍찐찔찜찝찡찢찧차착찬찮찰참찹찻찼창찾채책챈챌챔챕챗챘챙챠챤챦챨챰챵처척천철첨첩첫첬청체첵첸첼쳄쳅쳇쳉쳐쳔쳤쳬쳰촁초촉촌촐촘촙촛총촤촨촬촹최쵠쵤쵬쵭쵯쵱쵸춈추축춘출춤춥춧충춰췄췌췐취췬췰췸췹췻췽츄츈츌츔츙츠측츤츨츰츱츳층치칙친칟칠칡침칩칫칭카칵칸칼캄캅캇캉캐캑캔캘캠캡캣캤캥캬캭컁커컥컨컫컬컴컵컷컸컹케켁켄켈켐켑켓켕켜켠켤켬켭켯켰켱켸코콕콘콜콤콥콧콩콰콱콴콸쾀쾅쾌쾡쾨쾰쿄쿠쿡쿤쿨쿰쿱쿳쿵쿼퀀퀄퀑퀘퀭퀴퀵퀸퀼큄큅큇큉큐큔큘큠크큭큰클큼큽킁키킥킨킬킴킵킷킹타탁탄탈탉탐탑탓탔탕태택탠탤탬탭탯탰탱탸턍터턱턴털턺텀텁텃텄텅테텍텐텔템텝텟텡텨텬텼톄톈토톡톤톨톰톱톳통톺톼퇀퇘퇴퇸툇툉툐투툭툰툴툼툽툿퉁퉈퉜퉤튀튁튄튈튐튑튕튜튠튤튬튱트특튼튿틀틂틈틉틋틔틘틜틤틥티틱틴틸팀팁팃팅파팍팎판팔팖팜팝팟팠팡팥패팩팬팰팸팹팻팼팽퍄퍅퍼퍽펀펄펌펍펏펐펑페펙펜펠펨펩펫펭펴편펼폄폅폈평폐폘폡폣포폭폰폴폼폽폿퐁퐈퐝푀푄표푠푤푭푯푸푹푼푿풀풂품풉풋풍풔풩퓌퓐퓔퓜퓟퓨퓬퓰퓸퓻퓽프픈플픔픕픗피픽핀필핌핍핏핑하학한할핥함합핫항해핵핸핼햄햅햇했행햐향허헉헌헐헒험헙헛헝헤헥헨헬헴헵헷헹혀혁현혈혐협혓혔형혜혠혤혭호혹혼홀홅홈홉홋홍홑화확환활홧황홰홱홴횃횅회획횐횔횝횟횡효횬횰횹횻후훅훈훌훑훔훗훙훠훤훨훰훵훼훽휀휄휑휘휙휜휠휨휩휫휭휴휵휸휼흄흇흉흐흑흔흖흗흘흙흠흡흣흥흩희흰흴흼흽힁히힉힌힐힘힙힛힝";

/// Modern words missing from /usr/share/dict/words (a 1934 dictionary) that must never be read as Korean typos.
const EXTRA_ENGLISH: &[&str] = &[
    "pdf", "app", "apps", "api", "url", "usb", "wifi", "email", "gmail", "google", "github", "git", "notion",
    "slack", "excel", "word", "kakao", "naver", "youtube", "chrome", "safari", "finder", "iphone", "ipad",
    "mac", "macbook", "imac", "icloud", "onedrive", "dropbox", "zoom", "figma", "photoshop", "invoice", "login",
    "logout", "online", "offline", "website", "blog", "html", "css", "json", "csv", "xlsx", "docx", "pptx",
    "hwp", "hwpx", "jpg", "png", "heic", "zip", "dmg", "ios", "macos", "ok", "okay", "todo", "faq", "ceo",
    "cfo", "cto", "hr", "pr", "vat", "tax", "pos", "sns", "ux", "ui", "ai", "gpt", "claude", "codex", "readme",
    "changelog", "config", "setup", "backup", "update", "download", "upload", "inbox", "spam", "test", "demo",
];

fn jamo_for_key(c: char) -> Option<char> {
    if let Some(&(_, j)) = SHIFT_KEYS.iter().find(|(k, _)| *k == c) {
        return Some(j);
    }
    let lower = c.to_ascii_lowercase();
    KEYS.iter().find(|(k, _)| *k == lower).map(|&(_, j)| j)
}

fn key_for_jamo(j: char) -> Option<&'static str> {
    const TABLE: [(char, &str); 51] = [
        ('ㅂ', "q"), ('ㅈ', "w"), ('ㄷ', "e"), ('ㄱ', "r"), ('ㅅ', "t"), ('ㅛ', "y"), ('ㅕ', "u"), ('ㅑ', "i"),
        ('ㅐ', "o"), ('ㅔ', "p"), ('ㅁ', "a"), ('ㄴ', "s"), ('ㅇ', "d"), ('ㄹ', "f"), ('ㅎ', "g"), ('ㅗ', "h"),
        ('ㅓ', "j"), ('ㅏ', "k"), ('ㅣ', "l"), ('ㅋ', "z"), ('ㅌ', "x"), ('ㅊ', "c"), ('ㅍ', "v"), ('ㅠ', "b"),
        ('ㅜ', "n"), ('ㅡ', "m"), ('ㅃ', "Q"), ('ㅉ', "W"), ('ㄸ', "E"), ('ㄲ', "R"), ('ㅆ', "T"), ('ㅒ', "O"),
        ('ㅖ', "P"), ('ㅘ', "hk"), ('ㅙ', "ho"), ('ㅚ', "hl"), ('ㅝ', "nj"), ('ㅞ', "np"), ('ㅟ', "nl"),
        ('ㅢ', "ml"), ('ㄳ', "rt"), ('ㄵ', "sw"), ('ㄶ', "sg"), ('ㄺ', "fr"), ('ㄻ', "fa"), ('ㄼ', "fq"),
        ('ㄽ', "ft"), ('ㄾ', "fx"), ('ㄿ', "fv"), ('ㅀ', "fg"), ('ㅄ', "qt"),
    ];
    TABLE.iter().find(|(c, _)| *c == j).map(|&(_, k)| k)
}

fn is_vowel(j: char) -> bool {
    JUNG.contains(&j)
}

fn cho_index(j: char) -> Option<usize> {
    CHO.iter().position(|&c| c == j)
}

fn jung_index(j: char) -> Option<usize> {
    JUNG.iter().position(|&c| c == j)
}

fn jong_index(j: char) -> Option<usize> {
    JONG.iter().position(|&c| c == Some(j))
}

fn compose(cho: char, jung: char, jong: Option<char>) -> Option<char> {
    let l = cho_index(cho)?;
    let v = jung_index(jung)?;
    let t = match jong {
        Some(j) => jong_index(j)?,
        None => 0,
    };
    char::from_u32(0xAC00 + ((l * 21 + v) * 28 + t) as u32)
}

/// Keyboard composition state for one syllable.
#[derive(Default)]
struct Syllable {
    cho: Option<char>,
    jung: Option<char>,
    jong: Option<char>,
}

impl Syllable {
    fn flush(&mut self, out: &mut String) {
        match (self.cho, self.jung) {
            (Some(c), Some(v)) => {
                if let Some(s) = compose(c, v, self.jong) {
                    out.push(s);
                }
            }
            (Some(c), None) => out.push(c),
            (None, Some(v)) => out.push(v),
            (None, None) => {}
        }
        *self = Syllable::default();
    }
}

/// Feed jamo the way a 2-set Korean IME composes them.
pub fn compose_jamo(jamo: impl IntoIterator<Item = char>) -> String {
    let mut out = String::new();
    let mut s = Syllable::default();
    for j in jamo {
        if is_vowel(j) {
            if let Some(jong) = s.jong {
                // A final consonant moves to the next syllable (a double one splits: 닭+ㅏ -> 달가).
                let (keep, carry) = match JONG_PAIRS.iter().find(|(_, _, d)| *d == jong) {
                    Some(&(a, b, _)) => (Some(a), b),
                    None => (None, jong),
                };
                s.jong = keep;
                s.flush(&mut out);
                s.cho = Some(carry);
                s.jung = Some(j);
            } else if let Some(v) = s.jung {
                match VOWEL_PAIRS.iter().find(|(a, b, _)| *a == v && *b == j) {
                    Some(&(_, _, d)) => s.jung = Some(d),
                    None => {
                        s.flush(&mut out);
                        s.jung = Some(j);
                    }
                }
            } else {
                s.jung = Some(j);
            }
        } else if cho_index(j).is_some() {
            match (s.cho, s.jung, s.jong) {
                (Some(_), Some(_), None) if jong_index(j).is_some() => s.jong = Some(j),
                (Some(_), Some(_), Some(t)) => match JONG_PAIRS.iter().find(|(a, b, _)| *a == t && *b == j) {
                    Some(&(_, _, d)) => s.jong = Some(d),
                    None => {
                        s.flush(&mut out);
                        s.cho = Some(j);
                    }
                },
                _ => {
                    s.flush(&mut out);
                    s.cho = Some(j);
                }
            }
        } else {
            s.flush(&mut out);
            out.push(j);
        }
    }
    s.flush(&mut out);
    out
}

/// Text typed on a US keyboard -> what the 2-set Korean layout would have produced.
pub fn english_to_korean(text: &str) -> String {
    let mut out = String::new();
    let mut run: Vec<char> = Vec::new();
    for c in text.chars() {
        match jamo_for_key(c) {
            Some(j) if c.is_ascii_alphabetic() => run.push(j),
            _ => {
                out.push_str(&compose_jamo(run.drain(..)));
                out.push(c);
            }
        }
    }
    out.push_str(&compose_jamo(run));
    out
}

/// Hangul (syllables or compatibility jamo) -> the keys that type it on the 2-set layout.
pub fn korean_to_english(text: &str) -> String {
    let text = crate::search::hangul::normalize_hangul_nfc(text);
    let mut out = String::new();
    for c in text.chars() {
        let code = c as u32;
        if (0xAC00..=0xD7A3).contains(&code) {
            let idx = (code - 0xAC00) as usize;
            let parts = [Some(CHO[idx / (21 * 28)]), Some(JUNG[(idx / 28) % 21]), JONG[idx % 28]];
            for p in parts.into_iter().flatten() {
                out.push_str(key_for_jamo(p).unwrap_or(""));
            }
        } else if let Some(k) = key_for_jamo(c) {
            out.push_str(k);
        } else {
            out.push(c);
        }
    }
    out
}

fn ksx_syllables() -> &'static HashSet<char> {
    static SET: OnceLock<HashSet<char>> = OnceLock::new();
    SET.get_or_init(|| KSX1001_SYLLABLES.chars().collect())
}

/// Lower-case English words: /usr/share/dict/words (present on every macOS) plus [`EXTRA_ENGLISH`].
/// Loaded lazily, only once a query already looks like a Korean typo.
fn english_words() -> &'static HashSet<String> {
    static SET: OnceLock<HashSet<String>> = OnceLock::new();
    SET.get_or_init(|| {
        let mut set: HashSet<String> = EXTRA_ENGLISH.iter().map(|w| w.to_string()).collect();
        if let Ok(text) = std::fs::read_to_string("/usr/share/dict/words") {
            set.extend(text.lines().filter(|w| w.len() >= 2).map(|w| w.to_ascii_lowercase()));
        }
        set
    })
}

/// Dictionary word, or a regular inflection of one (the dictionary has no plurals: notes, files, updated).
fn is_english_word(w: &str) -> bool {
    let w = w.to_ascii_lowercase();
    let words = english_words();
    if words.contains(&w) {
        return true;
    }
    let stems = [("ies", "y"), ("es", ""), ("s", ""), ("ed", ""), ("ed", "e"), ("ing", ""), ("ing", "e"), ("er", ""), ("ly", "")];
    stems.iter().any(|(suffix, add)| {
        w.len() > suffix.len() + 2
            && w.ends_with(suffix)
            && words.contains(&format!("{}{}", &w[..w.len() - suffix.len()], add))
    })
}

fn has_hangul(s: &str) -> bool {
    s.chars().any(|c| {
        let u = c as u32;
        (0xAC00..=0xD7A3).contains(&u) || (0x3131..=0x3163).contains(&u) || (0x1100..=0x11FF).contains(&u)
    })
}

/// Letter runs of a token (`dkssud,` -> [`dkssud`]).
fn letter_runs(s: &str) -> Vec<&str> {
    s.split(|c: char| !c.is_ascii_alphabetic()).filter(|r| !r.is_empty()).collect()
}

/// `dkssudgktpdy` looks like Korean typed in English mode when every letter run turns into common
/// syllables (no stray jamo, all in KS X 1001) and none of the runs is an English word.
fn looks_like_korean_typo(q: &str) -> bool {
    if has_hangul(q) || !q.is_ascii() {
        return false;
    }
    let runs = letter_runs(q);
    let letters: usize = runs.iter().map(|r| r.len()).sum();
    if runs.is_empty() || letters < 3 {
        return false;
    }
    // ALL-CAPS words are acronyms (PDF, CEO), not typos.
    if runs.iter().any(|r| r.len() >= 2 && r.chars().all(|c| c.is_ascii_uppercase())) {
        return false;
    }
    let syllables = ksx_syllables();
    let mut syllable_count = 0;
    for run in &runs {
        let ko = english_to_korean(run);
        if ko.is_empty() || !ko.chars().all(|c| syllables.contains(&c)) {
            return false;
        }
        syllable_count += ko.chars().count();
    }
    // One syllable (dns -> 운, vps -> 펜) is too often an abbreviation.
    syllable_count >= 2 && !runs.iter().any(|r| is_english_word(r))
}

/// `ㅗ디ㅣㅐ` -> `hello` when every converted word is an English word of 3+ letters.
fn looks_like_english_typo(q: &str) -> Option<String> {
    if !has_hangul(q) {
        return None;
    }
    // Only Hangul, spaces and simple punctuation: a query mixing Korean and Latin words is intentional.
    if q.chars().any(|c| c.is_ascii_alphabetic()) {
        return None;
    }
    // English typed in Korean mode leaves a stray vowel (ㅗ디ㅣㅐ) or a syllable nobody writes. Real Korean
    // (무무 -> anan, 2024년 -> 2024sus) has neither, and consonant-only input (ㅅㄷㅁ) is a choseong search.
    let syllables = ksx_syllables();
    let odd = q.chars().any(|c| {
        let u = c as u32;
        (0x314F..=0x3163).contains(&u) || ((0xAC00..=0xD7A3).contains(&u) && !syllables.contains(&c))
    });
    if !odd {
        return None;
    }
    let en = korean_to_english(q);
    let runs = letter_runs(&en);
    if runs.is_empty() || runs.iter().any(|r| r.len() < 3 || r.chars().any(|c| c.is_ascii_uppercase())) {
        return None;
    }
    if runs.iter().all(|r| is_english_word(r)) { Some(en) } else { None }
}

fn row_to_korean(src: &str, ko: String) -> TypoRow {
    (format!("한글로 바꾸기 ({})", src), ko)
}

fn row_to_english(src: &str, en: String) -> TypoRow {
    (format!("영문으로 바꾸기 ({})", src), en)
}

/// Strip a forcing prefix (`한영 `, `ko `), case-insensitive.
fn forced_text(q: &str) -> Option<&str> {
    for prefix in ["한영 ", "ko ", "KO ", "Ko "] {
        if let Some(rest) = q.strip_prefix(prefix) {
            let rest = rest.trim();
            if !rest.is_empty() {
                return Some(rest);
            }
        }
    }
    None
}

/// True when the user asked for the conversion explicitly (`한영 …`, `ko …`): show it first.
/// Automatic rows go below the ranked results so Enter keeps opening the best match.
pub fn is_forced(query: &str) -> bool {
    forced_text(query.trim()).is_some()
}

/// Rows for the launcher. Empty when the query does not look like a 한/영 mistake.
pub fn evaluate(query: &str) -> Vec<TypoRow> {
    let q = query.trim();
    if q.is_empty() || q.chars().count() > 200 {
        return Vec::new();
    }
    if let Some(text) = forced_text(q) {
        return if has_hangul(text) {
            vec![row_to_english(text, korean_to_english(text))]
        } else {
            vec![row_to_korean(text, english_to_korean(text))]
        };
    }
    if looks_like_korean_typo(q) {
        return vec![row_to_korean(q, english_to_korean(q))];
    }
    if let Some(en) = looks_like_english_typo(q) {
        return vec![row_to_english(q, en)];
    }
    Vec::new()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn english_keys_compose_korean() {
        let cases = [
            ("dkssudgktpdy", "안녕하세요"),
            ("rkskek", "가나다"),
            ("gksrnrdj", "한국어"),
            ("rPdirtj", "계약서"),
            ("Rkcl", "까치"),
            ("Ekfrl", "딸기"),
            ("Qkd", "빵"),
            ("Tkd", "쌍"),
            ("Wkr", "짝"),
            ("dO", "얘"),
            ("dP", "예"),
            ("ekfr", "닭"),
            ("ekfrdl", "닭이"),
            ("dkswdk", "앉아"),
            ("dkswm", "안즈"),
            ("rkqt", "값"),
            ("rkqtdl", "값이"),
            ("tkfaa", "삶ㅁ"),
            ("ghkrdls", "확인"),
            ("dho", "왜"),
            ("ghldml", "회의"),
            ("dnjs", "원"),
            ("dnpqtkdlxm", "웹사이트"),
            ("dnlrl", "위기"),
            ("dmltk", "의사"),
            ("dkssud gktpdy!", "안녕 하세요!"),
            ("2026 rPdirtj.pdf", "2026 계약서.ㅔㅇㄹ"),
            ("k", "ㅏ"),
            ("r", "ㄱ"),
            ("rr", "ㄱㄱ"),
            ("hk", "ㅘ"),
        ];
        for (input, want) in cases {
            assert_eq!(english_to_korean(input), want, "input {input}");
        }
    }

    #[test]
    fn double_finals_split_before_a_vowel() {
        // ㄺ + ㅏ -> ㄹ stays, ㄱ moves: 달가
        assert_eq!(english_to_korean("ekfrk"), "달가");
        assert_eq!(english_to_korean("dksgdk"), "않아");
        assert_eq!(english_to_korean("dlfgdj"), "잃어");
        assert_eq!(english_to_korean("dlfgek"), "잃다");
        assert_eq!(english_to_korean("dkswrh"), "앉고");
        assert_eq!(english_to_korean("rkqtdmf"), "값을");
    }

    #[test]
    fn korean_back_to_keys() {
        let cases = [
            ("ㅗ디ㅣㅐ", "hello"),
            ("ㅑㅜ패ㅑㅊㄷ", "invoice"),
            ("안녕하세요", "dkssudgktpdy"),
            ("까치", "Rkcl"),
            ("얘", "dO"),
            ("닭", "ekfr"),
            ("값", "rkqt"),
            ("확인", "ghkrdls"),
            ("의", "dml"),
            ("ㅘ", "hk"),
            ("가 나!", "rk sk!"),
        ];
        for (input, want) in cases {
            assert_eq!(korean_to_english(input), want, "input {input}");
        }
        // NFD input (as macOS file names come) converts the same way.
        let nfd: String = "\u{1100}\u{1161}".to_string();
        assert_eq!(korean_to_english(&nfd), "rk");
    }

    #[test]
    fn round_trips() {
        for word in ["안녕하세요", "계약서", "견적서 양식", "닭갈비", "삶은 달걀", "의자 왜 없어", "꽃빵", "괜찮아요", "웬일", "읽었다"] {
            assert_eq!(english_to_korean(&korean_to_english(word)), word, "word {word}");
        }
        for word in ["hello", "invoice", "report", "meeting notes", "abc def"] {
            assert_eq!(korean_to_english(&english_to_korean(word)), word, "word {word}");
        }
    }

    #[test]
    fn auto_rows_for_typos() {
        assert_eq!(evaluate("dkssudgktpdy"), vec![("한글로 바꾸기 (dkssudgktpdy)".to_string(), "안녕하세요".to_string())]);
        assert_eq!(evaluate("rPdirtj")[0].1, "계약서");
        assert_eq!(evaluate("rkskek")[0].1, "가나다");
        assert_eq!(evaluate("dkssud gktpdy")[0].1, "안녕 하세요");
        assert_eq!(evaluate("ㅗ디ㅣㅐ"), vec![("영문으로 바꾸기 (ㅗ디ㅣㅐ)".to_string(), "hello".to_string())]);
        assert_eq!(evaluate("ㅑㅜ패ㅑㅊㄷ")[0].1, "invoice");
        assert_eq!(evaluate("ㅡㄷㄷ샤ㅜㅎ ㅜㅐㅅㄷㄴ")[0].1, "meeting notes");
    }

    #[test]
    fn no_rows_for_normal_queries() {
        for q in [
            "invoice", "report", "pdf", "PDF", "hello", "test", "meeting", "budget", "contract", "design", "apple",
            "chrome", "slack", "notion", "excel", "the", "dog", "and", "for", "go", "gmail", "readme", "changelog",
            "CHANGELOG", "README.md", "img.shields.io", "1+1", "2026", "ab", "ok", "계약서", "견적서 양식", "안녕하세요",
            "ㄱㅇㅅ", "위탁", "매출", "n 견적서", "cb", "Q4", "iPhone", "macOS", "dns", "vps", "xls", "apf", "2024년",
            "10년", "무무", "ㅅㄷㅁ", "ㅅㄷㄴㅅ", "notes", "files", "updated",
        ] {
            assert!(evaluate(q).is_empty(), "query {q} -> {:?}", evaluate(q));
        }
    }

    #[test]
    fn forced_prefix_always_converts() {
        assert_eq!(evaluate("한영 go")[0].1, "해");
        assert_eq!(evaluate("ko rk")[0].1, "가");
        assert_eq!(evaluate("KO dkssud")[0].1, "안녕");
        assert_eq!(evaluate("한영 해")[0].1, "go");
        assert_eq!(evaluate("한영 ㅅㄷㄴㅅ")[0].1, "test");
        assert!(is_forced("한영 rk") && !is_forced("rkskek"));
        assert!(evaluate("한영 ").is_empty());
        assert!(evaluate("한영").is_empty());
    }

    /// Through the real instant search: auto rows go below a strong match, first when matches are weak; forced rows first.
    #[test]
    fn instant_search_places_rows() {
        use crate::models::{InstantItem, InstantSearchRequest};
        let dir = std::env::temp_dir().join(format!("bbama_typo_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let mut db = crate::db::Database::open_in_memory().unwrap();
        let p = dir.join("dkssud_notes.md");
        std::fs::write(&p, "# notes\n\nbody\n").unwrap();
        let parsed = crate::parser::markdown::parse_native_file(&p, &dir).unwrap();
        db.upsert_parsed_document(&parsed).unwrap();
        let run = |q: &str| {
            let req: InstantSearchRequest = serde_json::from_str(&format!("{{\"query\":{q:?},\"limit\":12}}")).unwrap();
            crate::search::instant::instant_search(&db, &req).unwrap().items
        };
        let calc = |it: &InstantItem| match it {
            InstantItem::Tool { tool, result, .. } if tool == "hangul_typo" => Some(result.clone()),
            _ => None,
        };
        let items = run("dkssud");
        assert!(matches!(items.first(), Some(InstantItem::Document { .. })), "{items:?}");
        assert_eq!(items.last().and_then(calc).as_deref(), Some("안녕"));
        let one: InstantSearchRequest = serde_json::from_str(r#"{"query":"dkssud","limit":1}"#).unwrap();
        let best = crate::search::instant::instant_search(&db, &one).unwrap().items;
        assert!(matches!(best.as_slice(), [InstantItem::Document { .. }]), "{best:?}");
        // Only a weak body-text hit (no filename match): the conversion is what was meant, so it goes first.
        let log = dir.join("logs_result.md");
        std::fs::write(&log, "# log\n\nkey dkssudgktpdy value\n").unwrap();
        let parsed = crate::parser::markdown::parse_native_file(&log, &dir).unwrap();
        db.upsert_parsed_document(&parsed).unwrap();
        let run = |q: &str| {
            let req: InstantSearchRequest = serde_json::from_str(&format!("{{\"query\":{q:?},\"limit\":12}}")).unwrap();
            crate::search::instant::instant_search(&db, &req).unwrap().items
        };
        let items = run("dkssudgktpdy");
        assert_eq!(items.first().and_then(calc).as_deref(), Some("안녕하세요"), "{items:?}");
        assert!(items.iter().any(|it| matches!(it, InstantItem::Document { .. })), "{items:?}");
        let items = run("한영 dkssud");
        assert_eq!(items.first().and_then(calc).as_deref(), Some("안녕"));
        assert!(run("notes").iter().all(|it| calc(it).is_none()));
        assert!(run("dkssud .pdf").iter().all(|it| calc(it).is_none()));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn ksx_table_has_2350_syllables() {
        assert_eq!(KSX1001_SYLLABLES.chars().count(), 2350);
        assert!(ksx_syllables().contains(&'안') && !ksx_syllables().contains(&'앻'));
    }
}
