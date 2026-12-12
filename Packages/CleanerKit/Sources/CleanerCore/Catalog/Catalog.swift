/// The rules the app ships. Built from the per-category files in this folder.
///
/// Every rule the app can act on is listed here.
public enum Catalog {
    /// Every shipped rule, in catalog order.
    public static let all: [Rule] = CachesRules.all
        + LogsRules.all
        + TrashRules.all
        + BrowserRules.all
        + AppRules.all
        + DeveloperRules.all
        + MailRules.all
        + IOSRules.all
        + InstallersRules.all
        + SystemRules.all
}
