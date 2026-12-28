// Unit tests for runtime game_profile.tsv loading (dm/host/game_profile.c).
#include <game_profile.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int checks, fails;
#define CHECK(c, msg) do { checks++; if (!(c)) { fails++; fprintf(stderr, "FAIL: %s (%s:%d)\n", msg, __FILE__, __LINE__); } } while (0)

static void write_file(const char *path, const char *txt) {
    FILE *f = fopen(path, "w");
    if (!f) { perror(path); abort(); }
    fputs(txt, f);
    fclose(f);
}

int main(void) {
    char tmp[] = "/tmp/t_game_profile.XXXXXX";
    CHECK(mkdtemp(tmp) != NULL, "mkdtemp");
    char p1[512], p2[512];
    snprintf(p1, sizeof p1, "%s/single.tsv", tmp);
    snprintf(p2, sizeof p2, "%s/multi.tsv", tmp);

    // 1. Default profile before loading any file
    unsetenv("DM_GAME_PROFILE");
    unsetenv("DM_PROGRAM");
    CHECK(DM_GAME_SHARED_FONT_TTF == -1, "default shared_font_ttf is unset (-1)");
    CHECK(DM_GAME_NVN_API_MAJOR == 0, "default nvn_api_major is unset (0)");
    CHECK(dm_game_program_count() == 1, "default program count is 1");

    // 2. Single-program profile with optional overrides, build_modules, display_versions, upscaler_keys
    write_file(p1,
        "# comment line\n"
        "[program 0]\n"
        "id\t0100ABCDEF012000\n"
        "name\tTest Game\n"
        "program_id\t0x0100ABCDEF012000\n"
        "modules\tmain subsdk0 sdk\n"
        "build_module\taaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\tmain sdk\n"
        "display_version\taaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\t1.2.3\n"
        "romfs_marker\tSystem/Boot\n"
        "mem_reserve\t0x180000000\n"
        "mem_alias\t0x20000000\n"
        "mem_alias_align\t0x40000000\n"
        "mem_39bit\t1\n"
        "fps_max\t120\n"
        "fps_target\t60\n"
        "fps_hold\t0\n"
        "shared_font_ttf\t1\n"
        "nvn_api_major\t53\n"
        "nvn_api_minor\t313\n"
        "shader_key_skip_off\t0x770\n"
        "shader_key_skip_len\t0x78\n"
        "upscaler_keys\t1111111111111111,2222222222222222\n"
        "upscaler_n\t2\n");
    CHECK(dm_game_load_file(p1) == 1, "load single-program profile");
    CHECK(!strcmp(DM_GAME_ID, "0100ABCDEF012000"), "id");
    CHECK(!strcmp(DM_GAME_NAME, "Test Game"), "name");
    CHECK(DM_GAME_PROGRAM_ID == 0x0100ABCDEF012000ull, "program_id");
    CHECK(DM_GAME_NMOD == 3 && !strcmp(dm_game_cur()->modules[1], "subsdk0"), "modules");
    CHECK(dm_game_cur()->nbuild_modules == 1 && !strcmp(dm_game_cur()->build_modules[0].val, "main sdk"), "build_module");
    CHECK(dm_game_cur()->ndisplay_versions == 1 && !strcmp(dm_game_cur()->display_versions[0].val, "1.2.3"), "display_version");
    CHECK(!strcmp(DM_GAME_ROMFS_MARKER, "System/Boot"), "romfs_marker");
    CHECK(DM_GAME_MEM_RESERVE == 0x180000000ull && DM_GAME_MEM_ALIAS == 0x20000000ull && DM_GAME_MEM_ALIAS_ALIGN == 0x40000000ull, "memory fields");
    CHECK(DM_GAME_MEM_39BIT == 1 && DM_GAME_FPS_MAX == 120 && DM_GAME_FPS_TARGET == 60 && DM_GAME_FPS_HOLD == 0, "fps/39bit");
    CHECK(DM_GAME_SHARED_FONT_TTF == 1, "shared_font_ttf override");
    CHECK(DM_GAME_NVN_API_MAJOR == 53 && DM_GAME_NVN_API_MINOR == 313, "nvn_api override");
    CHECK(DM_GAME_SHADER_KEY_SKIP_OFF == 0x770u && DM_GAME_SHADER_KEY_SKIP_LEN == 0x78u, "shader_key_skip");
    CHECK(DM_GAME_UPSCALER_N == 2 && !strcmp(DM_GAME_UPSCALER_KEYS, "1111111111111111,2222222222222222"), "upscaler");

    // 3. Multi-program profile + DM_PROGRAM switching + dm_game_by_program
    write_file(p2,
        "[program 0]\n"
        "id\t010049900F546000\n"
        "name\tLauncher\n"
        "program_id\t0x010049900F546000\n"
        "modules\tmain sdk\n"
        "[program 3]\n"
        "id\t010049900F546003\n"
        "name\tGalaxy\n"
        "program_id\t0x010049900F546003\n"
        "modules\tmain sdk\n"
        "pad_layout\t2\n"
        "opmode\t0\n");
    setenv("DM_PROGRAM", "3", 1);
    CHECK(dm_game_load_file(p2) == 1, "load multi-program profile");
    CHECK(dm_game_program_count() == 2, "program count is 2");
    CHECK(!strcmp(DM_GAME_ID, "010049900F546003") && !strcmp(DM_GAME_NAME, "Galaxy"), "DM_PROGRAM=3 selected");
    CHECK(DM_GAME_PAD_LAYOUT == 2 && DM_GAME_OPMODE == 0, "program 3 fields");
    CHECK(DM_GAME_SHARED_FONT_TTF == -1 && DM_GAME_NVN_API_MAJOR == 0, "unset optional fields stay unset per program");
    CHECK(dm_game_by_program(0) && !strcmp(dm_game_by_program(0)->name, "Launcher"), "by_program(0)");
    CHECK(dm_game_by_program(3) && !strcmp(dm_game_by_program(3)->name, "Galaxy"), "by_program(3)");
    CHECK(dm_game_by_program(9) == NULL, "by_program(missing) is NULL");

    // Switching DM_PROGRAM and calling dm_game_init refreshes the active fast pointer.
    setenv("DM_PROGRAM", "0", 1);
    dm_game_init(NULL);
    CHECK(!strcmp(DM_GAME_ID, "010049900F546000") && !strcmp(DM_GAME_NAME, "Launcher"), "DM_PROGRAM=0 refreshed on dm_game_init");

    // 4. Override takes precedence and restores cleanly
    dm_game_t ov;
    dm_game_default_fill(&ov);
    ov.id = "OVERRIDE00000000";
    dm_game_set_override(&ov);
    CHECK(!strcmp(DM_GAME_ID, "OVERRIDE00000000"), "override active");
    dm_game_set_override(NULL);
    CHECK(!strcmp(DM_GAME_ID, "010049900F546000"), "override cleared");

    // Packaged game.tsv files use 16-digit hexadecimal IDs without a 0x prefix.
    write_file(p1, "title_id\t0400C3F00006E000\nprogram_id\t0400C3F00006E000\n");
    CHECK(dm_game_load_file(p1) == 1, "load raw game profile");
    CHECK(!strcmp(DM_GAME_ID, "0400C3F00006E000"), "raw title_id");
    CHECK(DM_GAME_PROGRAM_ID == 0x0400C3F00006E000ull, "raw hexadecimal program_id");
    write_file(p1,
        "title_id\t0400C3F00006E000\n"
        "build\tv0\t1.0.0\tmain=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\tsdk=cccccccccccccccccccccccccccccccc\tsubsdk9=99999999999999999999999999999999\tsubsdk0=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n"
        "build\tv1\t1.8.0\tmain=dddddddddddddddddddddddddddddddd\tsubsdk0=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\tsubsdk1=ffffffffffffffffffffffffffffffff\tsdk=cccccccccccccccccccccccccccccccc\n"
        "modules\tmain subsdk0 subsdk1 sdk\n");
    CHECK(dm_game_load_file(p1) == 1, "load raw multi-build profile");
    CHECK(dm_game_cur()->nbuild_modules == 2, "raw build rows name each build's modules");
    if (dm_game_cur()->nbuild_modules == 2) {
        CHECK(!strcmp(dm_game_cur()->build_modules[0].key, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"), "raw base build ID");
        CHECK(!strcmp(dm_game_cur()->build_modules[0].val, "main subsdk0 sdk"), "raw base excludes update-only module");
        CHECK(!strcmp(dm_game_cur()->build_modules[1].val, "main subsdk0 subsdk1 sdk"), "raw update includes update-only module");
    }
    CHECK(dm_game_cur()->ndisplay_versions == 2, "raw build rows preserve display versions");
    write_file(p1,
        "modules\tmain subsdk0 sdk\n"
        "build\tv0\t1.0\tmain=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\tsdk=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n"
        "build\tv1\t1.1\tmain=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\tsubsdk0=cccccccccccccccccccccccccccccccc\tsdk=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n");
    CHECK(dm_game_load_file(p1), "load repeated main build ID");
    CHECK(dm_game_cur()->nbuild_modules == 1 && !strcmp(dm_game_cur()->build_modules[0].val, "main subsdk0 sdk"), "last row wins for repeated main build ID");
    write_file(p1, "name\tBroken\nbuild\tv0\t1.0.0\tmain=\n");
    CHECK(!dm_game_load_file(p1), "reject malformed raw build entry");
    CHECK(!strcmp(DM_GAME_NAME, "default"), "failed profile load leaves safe defaults");
    write_file(p1, "title_id\t0100000000010000\nprogram_id\t0100000000010000\n");
    CHECK(dm_game_load_file(p1) == 1, "load numeric-only raw game profile");
    CHECK(DM_GAME_PROGRAM_ID == 0x0100000000010000ull, "numeric-only program_id is hexadecimal");

    unlink(p1);
    unlink(p2);
    rmdir(tmp);
    printf("game_profile: %d checks, %d failed\n", checks, fails);
    return fails != 0;
}
