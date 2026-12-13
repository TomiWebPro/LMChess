/// ABI values used by the bundled-engine resolver on native platforms.
enum Abi {
  linuxX64,
  linuxArm64,
  macosX64,
  macosArm64,
  windowsX64,
  windowsArm64,
  androidArm64,
  androidArm;

  static Abi current() => throw UnsupportedError('No native ABI on web');
}
