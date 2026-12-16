/// Public project links exposed consistently across desktop and mobile UI.
abstract final class CommunityLinks {
  static const github = 'https://github.com/fuilyha56-wq/L.F.Novel.launcher';
  static const website = 'https://nai.lycoris-radiata.fans';

  // Never use the public website as an OAuth relay or image upload endpoint.
  static const discord = String.fromEnvironment('LFN_DISCORD_INVITE');
  static const discordRelay = String.fromEnvironment('LFN_DISCORD_RELAY');

  static bool get discordSharingEnabled =>
      discord.startsWith('https://') &&
      discordRelay.startsWith('https://') &&
      discordRelay != website;
}
