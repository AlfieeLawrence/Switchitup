#include "../account_users.h"
#include <assert.h>
#include <string.h>

int main(void) {
    char path[128];
    const char *legacy = "/saves/0400000000000000";
    const char *nested = "/saves/User 1/0400000000000000";
    dm_account_use_nested_saves(0);
    assert(!dm_account_save_dir(path, sizeof path, legacy, 1));
    assert(!strcmp(path, "/saves/0400000000000000_user2"));
    dm_account_use_nested_saves(1);
    assert(!dm_account_save_dir(path, sizeof path, nested, 0));
    assert(!strcmp(path, nested));
    assert(!dm_account_save_dir(path, sizeof path, nested, 1));
    assert(!strcmp(path, "/saves/User 2/0400000000000000"));
    assert(!dm_account_save_dir(path, sizeof path, nested, 7));
    assert(!strcmp(path, "/saves/User 8/0400000000000000"));
    assert(dm_account_save_dir(path, sizeof path, legacy, 1));
    assert(dm_account_save_dir(path, 8, nested, 1));
    dm_account_use_nested_saves(0);
    assert(!dm_account_save_dir(path, sizeof path, legacy, 7));
    assert(!strcmp(path, "/saves/0400000000000000_user8"));
    return 0;
}
