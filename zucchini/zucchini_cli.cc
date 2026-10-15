// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

#include "zucchini_api.h"

namespace {

bool ReadFileContents(const std::string& path, std::vector<uint8_t>* buffer) {
  std::ifstream file(path, std::ios::binary | std::ios::ate);
  if (!file.is_open()) {
    std::cerr << "Failed to open file for reading: " << path << "\n";
    return false;
  }
  std::streamsize size = file.tellg();
  if (size < 0) {
    std::cerr << "Failed to determine file size: " << path << "\n";
    return false;
  }
  file.seekg(0, std::ios::beg);
  buffer->resize(size);
  if (size > 0 && !file.read(reinterpret_cast<char*>(buffer->data()), size)) {
    std::cerr << "Failed to read file contents: " << path << "\n";
    return false;
  }
  return true;
}

bool WriteFileContents(const std::string& path, const uint8_t* data, size_t size) {
  std::ofstream file(path, std::ios::binary | std::ios::trunc);
  if (!file.is_open()) {
    std::cerr << "Failed to open file for writing: " << path << "\n";
    return false;
  }
  if (size > 0 && !file.write(reinterpret_cast<const char*>(data), size)) {
    std::cerr << "Failed to write file contents: " << path << "\n";
    return false;
  }
  return true;
}

void PrintUsage(const char* prog) {
  std::cerr << "Usage:\n"
            << "  " << prog << " split <input_binary> <skeleton_out> <refs_out>\n"
            << "  " << prog << " merge <skeleton_in> <refs_in> <output_binary>\n"
            << "  " << prog << " gen <old_file> <new_file> <patch_file>\n"
            << "  " << prog << " apply <old_file> <patch_file> <new_file>\n";
}

}  // namespace

int main(int argc, char* argv[]) {
  if (argc < 2) {
    PrintUsage(argv[0]);
    return 1;
  }

  std::string cmd = argv[1];

  if (cmd == "-split" || cmd == "split" || cmd == "--split") {
    if (argc < 5) {
      PrintUsage(argv[0]);
      return 1;
    }
    std::string input_path = argv[2];
    std::string skeleton_path = argv[3];
    std::string refs_path = argv[4];

    std::vector<uint8_t> input_data;
    if (!ReadFileContents(input_path, &input_data)) return 2;

    uint8_t* skeleton_out = nullptr;
    size_t skeleton_size = 0;
    uint8_t* refs_out = nullptr;
    size_t refs_size = 0;

    int status = zucchini_split(input_data.data(), input_data.size(),
                                &skeleton_out, &skeleton_size,
                                &refs_out, &refs_size);
    if (status != 0) {
      std::cerr << "zucchini_split failed with code " << status << "\n";
      return status;
    }

    if (!WriteFileContents(skeleton_path, skeleton_out, skeleton_size)) {
      free(skeleton_out);
      free(refs_out);
      return 3;
    }
    if (!WriteFileContents(refs_path, refs_out, refs_size)) {
      free(skeleton_out);
      free(refs_out);
      return 3;
    }

    free(skeleton_out);
    free(refs_out);
    return 0;
  } else if (cmd == "-merge" || cmd == "merge" || cmd == "--merge") {
    if (argc < 5) {
      PrintUsage(argv[0]);
      return 1;
    }
    std::string skeleton_path = argv[2];
    std::string refs_path = argv[3];
    std::string output_path = argv[4];

    std::vector<uint8_t> skeleton_data, refs_data;
    if (!ReadFileContents(skeleton_path, &skeleton_data)) return 2;
    if (!ReadFileContents(refs_path, &refs_data)) return 2;

    uint8_t* output_out = nullptr;
    size_t output_size = 0;

    int status = zucchini_merge(skeleton_data.data(), skeleton_data.size(),
                                refs_data.data(), refs_data.size(),
                                &output_out, &output_size);
    if (status != 0) {
      std::cerr << "zucchini_merge failed with code " << status << "\n";
      return status;
    }

    if (!WriteFileContents(output_path, output_out, output_size)) {
      free(output_out);
      return 3;
    }

    free(output_out);
    return 0;
  } else if (cmd == "-gen" || cmd == "gen" || cmd == "--gen") {
    if (argc < 5) {
      PrintUsage(argv[0]);
      return 1;
    }
    std::string old_path = argv[2];
    std::string new_path = argv[3];
    std::string patch_path = argv[4];

    std::vector<uint8_t> old_data, new_data;
    if (!ReadFileContents(old_path, &old_data)) return 2;
    if (!ReadFileContents(new_path, &new_data)) return 2;

    uint8_t* patch_out = nullptr;
    size_t patch_size = 0;
    int status = zucchini_gen(old_data.data(), old_data.size(),
                              new_data.data(), new_data.size(),
                              &patch_out, &patch_size);
    if (status != 0) {
      std::cerr << "zucchini_gen failed with code " << status << "\n";
      return status;
    }

    if (!WriteFileContents(patch_path, patch_out, patch_size)) {
      free(patch_out);
      return 3;
    }
    free(patch_out);
    return 0;
  } else if (cmd == "-apply" || cmd == "apply" || cmd == "--apply") {
    if (argc < 5) {
      PrintUsage(argv[0]);
      return 1;
    }
    std::string old_path = argv[2];
    std::string patch_path = argv[3];
    std::string new_path = argv[4];

    std::vector<uint8_t> old_data, patch_data;
    if (!ReadFileContents(old_path, &old_data)) return 2;
    if (!ReadFileContents(patch_path, &patch_data)) return 2;

    uint8_t* new_out = nullptr;
    size_t new_size = 0;
    int status = zucchini_apply(old_data.data(), old_data.size(),
                                patch_data.data(), patch_data.size(),
                                &new_out, &new_size);
    if (status != 0) {
      std::cerr << "zucchini_apply failed with code " << status << "\n";
      return status;
    }

    if (!WriteFileContents(new_path, new_out, new_size)) {
      free(new_out);
      return 3;
    }
    free(new_out);
    return 0;
  } else {
    std::cerr << "Unknown command: " << cmd << "\n";
    PrintUsage(argv[0]);
    return 1;
  }
}
